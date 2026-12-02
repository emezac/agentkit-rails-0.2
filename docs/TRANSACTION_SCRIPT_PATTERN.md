# Patrón Transaction Script sobre `agentkit-rails`

Cuando construyes una aplicación SaaS sobre `agentkit-rails` (especialmente si varios *coding agents* y humanos trabajan en paralelo), evita dos extremos:

1. **Sobre-abstracción DRY:** jerarquías de herencia profunda, *concerns* implícitos y *callbacks* ocultos que obligan a leer 10 archivos para entender una operación y generan colisiones entre agentes.
2. **SQL crudo sin frontera:** duplicar consultas sin envolver en decenas de scripts hasta que uno olvida `WHERE tenant_key = ?` o el *row-lock* transaccional.

El punto dulce es combinar **Transaction Scripts planos y autocontenidos** para la lógica de negocio con las **fronteras duras de `agentkit-rails`** (`Scope`, `ActiveRecordSource`, `DecisionGate`, `Flow` tipado y `HITL`) para acceso, evidencia y autoridad.

---

## Reglas del patrón

* **1 archivo = 1 operación de negocio:** todo el flujo de un caso de uso se lee de arriba a abajo sin saltar por cinco capas de servicios.
* **Contratos tipados en cada frontera:** declara `input_schema:` y `output_schema:` en cada `step` de `Agentkit::Flow` para que cualquier dato malformado falle cerrado antes de llegar al siguiente paso.
* **Cero autoridad silenciosa:** el *Transaction Script* consulta y decide mediante `Knowledge::DecisionGate` (bajo lock de fila y `Scope` multi-tenant) y deriva excepciones a `HITL`, nunca ejecuta efectos externos sin compuerta.

---

## Ejemplo de referencia: Resolución de disputa de factura

```ruby
# app/flows/resolve_invoice_dispute_flow.rb
# frozen_string_literal: true

# Transaction Script autocontenido para evaluar una disputa de factura.
# - Cada paso es un procedimiento plano con contrato JSON explícito.
# - El aislamiento por tenant, el lock de fila y la evidencia auditable
#   viven en Agentkit::Scope, ActiveRecordSource, DecisionGate y HITL.
class ResolveInvoiceDisputeFlow < Agentkit::Flow
  INPUT_SCHEMA = {
    type: "object",
    additionalProperties: false,
    required: %w[invoice_id claimed_amount_cents reason],
    properties: {
      invoice_id:           { type: "integer" },
      claimed_amount_cents: { type: "integer" },
      reason:               { type: "string" }
    }
  }.freeze

  VERDICT_SCHEMA = {
    type: "object",
    additionalProperties: false,
    required: %w[invoice_id status evidence_digest],
    properties: {
      invoice_id:      { type: "integer" },
      status:          { type: "string", enum: %w[entailed not_entailed incomplete] },
      evidence_digest: { type: "string" }
    }
  }.freeze

  OUTCOME_SCHEMA = {
    type: "object",
    additionalProperties: false,
    required: %w[action invoice_id],
    properties: {
      action:        { type: "string", enum: %w[credit_queued hitl_requested evidence_requested denied] },
      invoice_id:    { type: "integer" },
      suggestion_id: { type: %w[integer string null] }
    }
  }.freeze

  # Paso 1: Reconstruye evidencia autorizada bajo lock y evalúa reglas versionadas.
  step :evaluate_policy,
       input_schema: INPUT_SCHEMA,
       output_schema: VERDICT_SCHEMA do |input, ctx|
    scope = Agentkit::Scope.resolve(context: ctx)
    decision = DisputeDecisionGate.check!(
      args: { "id" => input.fetch("invoice_id") },
      context: ctx
    )

    {
      "invoice_id"      => input.fetch("invoice_id"),
      "status"          => decision.status, # "entailed" | "not_entailed" | "incomplete"
      "evidence_digest" => decision.digest
    }
  end

  # Paso 2: Traduce el veredicto verificado a una acción acotada o escalación HITL.
  step :route_resolution,
       input: ->(flow_ctx) {
         flow_ctx[:evaluate_policy].value.merge(
           "claimed_amount_cents" => flow_ctx.input.fetch("claimed_amount_cents"),
           "reason"               => flow_ctx.input.fetch("reason")
         )
       },
       output_schema: OUTCOME_SCHEMA do |data, ctx|
    invoice_id = data.fetch("invoice_id")

    case data.fetch("status")
    when "incomplete"
      { "action" => "evidence_requested", "invoice_id" => invoice_id, "suggestion_id" => nil }
    when "not_entailed"
      { "action" => "denied", "invoice_id" => invoice_id, "suggestion_id" => nil }
    when "entailed"
      # Montos altos siempre pasan por revisión humana (HITL), nunca efecto directo.
      if data.fetch("claimed_amount_cents") > 50_000
        suggestion = Agentkit::HITL.suggest!(
          type: "invoice_credit_note",
          title: "Aprobar nota de crédito para factura ##{invoice_id}",
          source_agent: name,
          idempotency_key: "dispute:#{invoice_id}:#{data.fetch('evidence_digest')}",
          payload: data,
          context: ctx
        )
        { "action" => "hitl_requested", "invoice_id" => invoice_id, "suggestion_id" => suggestion.id }
      else
        # Encola intención idempotente en el outbox del host Rails.
        CreditNoteOutbox.enqueue!(
          invoice_id: invoice_id,
          amount_cents: data.fetch("claimed_amount_cents"),
          evidence_digest: data.fetch("evidence_digest"),
          context: ctx
        )
        { "action" => "credit_queued", "invoice_id" => invoice_id, "suggestion_id" => nil }
      end
    end
  end
end
```

---

## Por qué este patrón funciona bien con agentes y equipos Rails

| Propiedad | Qué aporta el Transaction Script | Qué garantiza `agentkit-rails` |
| :--- | :--- | :--- |
| **Legibilidad local** | Toda la operación cabe en un archivo sin herencia oculta. | Validación estática del grafo y de los schemas al arrancar (`Flow.validate!`). |
| **Paralelismo de *coding agents*** | Un agente puede crear o editar `ResolveInvoiceDisputeFlow` sin tocar otros flujos. | Cada paso valida sus bordes con `input_schema:` y `output_schema:`. |
| **Seguridad en producción** | Cero SQL crudo ad-hoc en el controlador o script. | `Scope`, `ActiveRecordSource`, `DecisionGate`, `HITL` y `Audit` firmado garantizan aislamiento por tenant y trazabilidad. |
