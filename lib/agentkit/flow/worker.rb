# frozen_string_literal: true

module Agentkit
  class Flow
    # The three entry points a job backend calls. They live here, not in the
    # ActiveJob classes, so the async path is testable without Rails: the test
    # dispatcher drives exactly the same code a Sidekiq worker would.
    #
    # The advance loop is a fixed point over persisted state, not a chain of
    # nested continuations — that is what lets a run resume from any crash point
    # by simply re-reading the database.
    module Worker
      module_function

      # Walk the graph as far as it can go, then stop. Called on start, after a
      # barrier releases, and after a human gate resolves.
      def advance(run_uuid, scope = nil)
        store = Flow.shared_store
        resolved_scope = Scope.resolve(scope)
        run   = store.find_run_by_uuid(run_uuid, scope: resolved_scope)
        return log("run #{run_uuid} not found") if run.nil?
        return if run.finished?

        flow = Registry.find(run.flow_name)
        return log("flow #{run.flow_name} is not loaded") if flow.nil?

        return unless authorized_run?(run, store, "advance")

        ctx = rebuild_context(run)
        Agentkit.with_context(ctx) do
          Executor.new(definition: flow.definition, run: run, store: store,
                       context: ctx, input: run.input, mode: :async).call
        end
      end

      # One branch of a fan-out. Everything it needs is in its own step row, so
      # it can execute on any worker without the parent still being alive.
      def run_branch(run_uuid, step_id, scope = nil)
        execute_branch_job(run_uuid, step_id, Scope.resolve(scope))
      end

      def retry_stale_branch!(run_uuid, step_id, context:, authorize:)
        unless authorize.respond_to?(:call) && !context.principal.to_s.empty?
          raise ConfigurationError, "branch retry requires a principal and authorization callback"
        end
        unless Flow.shared_store.is_a?(Store::ActiveRecordStore)
          raise ConfigurationError, "branch retry requires the ActiveRecord Flow store"
        end

        scope = Scope.resolve(context: context)
        execute_branch_job(run_uuid, step_id, scope, retry_context: context, authorize: authorize)
      end

      def execute_branch_job(run_uuid, step_id, resolved_scope, retry_context: nil, authorize: nil)
        store = Flow.shared_store
        run   = store.find_run_by_uuid(run_uuid, scope: resolved_scope)
        return log("run #{run_uuid} not found") if run.nil?
        if retry_context && (run.account_id.to_s != resolved_scope.account_id.to_s ||
            run.tenant_key != (resolved_scope.tenant_key || "__global__"))
          raise PolicyDenied, "branch retry is outside the current scope"
        end

        step = store.find_step(run, step_id, scope: resolved_scope)
        return log("step #{step_id} not found") if step.nil?

        if step.settled?
          Telemetry.emit("flow.branch.redelivered", dims: { flow: run.flow_name, step: step.step_name })
          return
        end
        return if run.finished?
        return advance(run_uuid, resolved_scope) if run.timed_out?

        barrier = store.find_step(run, step.parent_step_id, scope: resolved_scope)
        flow    = Registry.find(run.flow_name)
        node    = flow&.definition&.node(step.step_name)
        return log("node #{step.step_name} missing") if node.nil?

        if retry_context
          recorded_age = step.input["retry_stale_after"]
          unless step.kind == "branch" && node.is_a?(Nodes::ParallelNode) && node.stale_retry_enabled? &&
                 recorded_age.is_a?(Integer) && recorded_age.positive? && flow.definition.version.to_s == run.flow_version.to_s &&
                 authorize.call(run.run_id, step.id, retry_context) == true
            raise PolicyDenied, "stale branch retry is not authorized"
          end
          stale_before = Time.now - [recorded_age, node.retry_stale_after].max
        end
        return unless authorized_run?(run, store, "branch")

        # A duplicate job can arrive before the first worker records a result.
        if store.respond_to?(:claim_branch_attempt)
          claimed = attempt = store.claim_branch_attempt(step, stale_before: stale_before)
        else
          claimed = store.claim_step(step)
        end
        unless claimed
          Telemetry.emit("flow.branch.redelivered", dims: { flow: run.flow_name, step: step.step_name })
          return
        end

        ctx    = rebuild_context(run)
        result = Agentkit.with_context(ctx) { execute_branch(node, step, ctx, store) }

        status = result.ok? ? "completed" : "failed"
        remaining = if attempt
                      store.close_and_decrement(step, barrier, status: status, branch_attempt: attempt) do
                        { "result" => Coder.dump(result, store: store) }
                      end
                    else
                      store.close_and_decrement(step, barrier, status: status, output: { "result" => Coder.dump(result, store: store) })
                    end
        return unless step.settled?

        Telemetry.emit("flow.branch.completed",
                       dims: { flow: run.flow_name, step: step.step_name,
                               status: result.ok? ? "ok" : "error" },
                       measures: { remaining: remaining.to_i })

        # "Last one turns off the lights": exactly one branch sees zero and
        # releases the join. No polling, no arbitrary delay.
        Flow.dispatcher.advance(run_uuid, resolved_scope) if run.timed_out? || (remaining && remaining <= 0)
      end
      private_class_method :execute_branch_job

      # Fired once per join, scheduled at fan-out time.
      def join_timeout(run_uuid, step_id, policy = "fail", scope = nil)
        store   = Flow.shared_store
        resolved_scope = Scope.resolve(scope)
        run     = store.find_run_by_uuid(run_uuid, scope: resolved_scope)
        return if run.nil? || run.finished?
        return advance(run_uuid, resolved_scope) if run.timed_out?

        barrier = store.find_step(run, step_id, scope: resolved_scope)
        return if barrier.nil? || barrier.pending_count.to_i <= 0 # already released

        Telemetry.emit("flow.join.timeout",
                       dims: { flow: run.flow_name, step: barrier.step_name, policy: policy },
                       measures: { pending: barrier.pending_count.to_i })

        cancel_stragglers(run, barrier, store)

        case policy.to_s
        when "continue_with_partial"
          store.update_step(barrier, pending_count: 0, status: "completed", finished_at: Time.now)
          Flow.dispatcher.advance(run_uuid, resolved_scope)
        when "compensate"
          # Route the failure back through the executor so `on_error` handlers
          # and the saga compensations actually run. Marking the run failed here
          # would skip both.
          store.update_step(barrier, pending_count: 0, status: "timed_out", finished_at: Time.now)
          Flow.dispatcher.advance(run_uuid, resolved_scope)
        else # :fail — stop now, no compensation
          store.update_step(barrier, pending_count: 0, status: "timed_out", finished_at: Time.now)
          store.update_run(run, status: "failed", finished_at: Time.now,
                                error: { reason: "join timeout", step: barrier.step_name })
        end
      end

      # A branch that reports after the timeout must not resurrect the barrier.
      def cancel_stragglers(run, barrier, store)
        run.children_of(barrier.id).reject(&:settled?).each do |child|
          store.update_step(child, status: "cancelled", finished_at: Time.now)
        end
      end

      # ─── helpers ─────────────────────────────────────────────────────────────

      def execute_branch(node, step, ctx, store)
        payload = Coder.load(step.input["payload"], store: store)
        target  = resolve_branch_target(node, step)

        Result.capture { invoke_target(target, node, payload, ctx, step) }
      end

      def invoke_target(target, node, payload, ctx, step)
        return node.block.call(payload) if target.nil? && node.respond_to?(:block) && node.block
        raise FlowError, "branch #{step.step_key} has no callable target" if target.nil?
        return target.call(payload, context: ctx) if target.respond_to?(:call) && !target.is_a?(Class)

        instance = target.respond_to?(:new) ? target.new(context: ctx) : target
        instance.method(:call).arity.zero? ? instance.call : instance.call(payload)
      end

      # Resolution order matters. The node itself is the source of truth — that
      # keeps anonymous classes working in-process. The serialized class name is
      # the fallback for the case the node cannot answer: a different worker
      # process, where `over:` was a lambda whose result is gone.
      def resolve_branch_target(node, step)
        index = step.input["index"].to_i
        over  = node.respond_to?(:over) ? node.over : nil
        return over[index] if over.is_a?(Array) && over[index]
        return node.agent if node.respond_to?(:agent) && node.agent

        name = step.input["target"]
        return nil if name.nil?

        begin
          Object.const_get(name)
        rescue NameError
          raise FlowError, "branch target #{name} is not resolvable in this process"
        end
      end

      def rebuild_context(run)
        mandate = TaskMandate.mandate_data(run)
        Context.new(run_id: run.run_id, trace_id: run.context["trace_id"] || run.run_id,
                    tenant_key: run.tenant_key, account: mandate && run.account_id,
                    user: mandate && run.user_id, principal: mandate && mandate["requester"],
                    metadata: { resumed: true, task_mandate: mandate }.compact)
      end

      def authorized_run?(run, store, phase)
        TaskMandate.guard_run!(run, phase: phase)
      rescue PolicyDenied => error
        store.update_run(run, status: "waiting_human", error: { "reason" => "mandate_denied", "code" => error.class.name })
        Telemetry.emit("flow.mandate_denied", dims: { flow: run.flow_name, phase: phase })
        false
      end

      def log(message)
        Agentkit.logger&.warn("[AgentKit::Flow::Worker] #{message}")
        nil
      end
    end
  end
end
