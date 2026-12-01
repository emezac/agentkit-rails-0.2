# frozen_string_literal: true

require "open3"
require_relative "behavior_map"

class BehaviorPilot
  FILE = "docs/data/behavior_pilot.json"
  ARMS = %w[baseline assisted].freeze
  SEARCH_ROOTS = %w[app lib db config].freeze
  STOP_WORDS = %w[the and with what where which how does from that when should would can could into for after before still its are].freeze

  def initialize(root:)
    @root = root
    @fixture = JSON.parse(File.read(File.join(root, FILE)))
    @revision = @fixture.fetch("revision")
    @budget = @fixture.fetch("path_budget")
    @cases = @fixture.fetch("cases")
    raise ArgumentError, "expected an exact Git commit" unless @revision.match?(/\A[0-9a-f]{40}\z/)

    git("cat-file", "-e", "#{@revision}^{commit}")
    @map = BehaviorMap.new(root: root)
    @map_digest = Digest::SHA256.file(File.join(root, BehaviorMap::FILE)).hexdigest
    @blobs = {}
    @hits = {}
  end

  def inputs(arm: "baseline")
    raise ArgumentError, "unknown evaluation arm #{arm.inspect}" unless ARMS.include?(arm)

    cases = @cases.map do |entry|
      request = entry.slice("id", "request")
      if arm == "assisted"
        request["behavior_context"] = mapped_behaviors(entry.fetch("request")).map do |detail|
          detail.slice("id", "summary", "state", "failure_paths").merge(
            "anchors" => detail.fetch("anchors").reject { |anchor| anchor.key?("example") }
                               .map { |anchor| anchor.slice("id", "path", "symbol", "line", "why") }
          )
        end
      end
      request
    end
    { "revision" => @revision, "map_sha256" => @map_digest, "path_budget" => @budget, "cases" => cases }
  end

  def run(predictions: nil)
    validate_run!(predictions) if predictions
    results = @cases.map do |entry|
      id = entry.fetch("id")
      expected = entry.fetch("required_paths")
      arms = predictions ? predictions.fetch("cases").fetch(id) : retrieve(entry.fetch("request"))
      raise ArgumentError, "expected both arms for #{id}" unless arms.keys.sort == ARMS.sort

      scored = ARMS.to_h do |arm|
        prediction = arms.fetch(arm)
        paths = prediction.fetch("paths")
        validate_paths!(paths, id, arm)
        tokens = prediction.fetch("planner_tokens") if predictions
        if predictions && !(tokens.is_a?(Integer) && tokens.between?(1, predictions.fetch("max_planner_tokens")))
          raise ArgumentError, "invalid planner token count for #{id}/#{arm}"
        end
        [arm, { "paths" => paths, "matches" => (paths & expected).size, "omitted" => expected - paths,
                "outside_reference" => paths - expected, "planner_tokens" => tokens }]
      end
      entry.merge("arms" => scored)
    end
    {
      "revision" => @revision, "map_sha256" => @map_digest, "path_budget" => @budget,
      "mode" => predictions ? "recorded_plans" : "offline_retrieval",
      "model" => predictions&.fetch("model"), "max_planner_tokens" => predictions&.fetch("max_planner_tokens"),
      "totals" => ARMS.to_h { |arm| [arm, totals(results, arm, predictions)] }, "cases" => results
    }
  end

  private

  def retrieve(request)
    terms = BehaviorMap.terms(request) - STOP_WORDS
    scores = Hash.new(0)
    terms.each do |term|
      matching_paths(term).each { |path| scores[path] += 1 }
    end

    hints = {}
    mapped_behaviors(request).each do |detail|
      detail.fetch("anchors").reject { |anchor| anchor.key?("example") }.each do |anchor|
        path = anchor.fetch("path")
        relevance = (terms & BehaviorMap.terms(anchor.fetch("why"))).size
        hints[path] = [hints.fetch(path, 0), 2 + relevance].max
      end
    end
    assisted = scores.merge(hints) { |_path, lexical, hint| lexical + hint }
    { "baseline" => { "paths" => ranked_paths(scores) }, "assisted" => { "paths" => ranked_paths(assisted) } }
  end

  def mapped_behaviors(request)
    @map.find(request).map { |behavior| @map.describe(behavior.fetch("id"), source: method(:blob)) }
  end

  def ranked_paths(scores)
    scores.sort_by { |path, score| [-score, path] }.first(@budget).map(&:first)
  end

  def matching_paths(term)
    @hits[term] ||= git("grep", "-z", "-l", "-I", "-i", "-w", "-F", "-e", term, @revision, "--", *SEARCH_ROOTS,
      allow_no_match: true).split("\0").map { |path| path.delete_prefix("#{@revision}:") }
  end

  def blob(path)
    return @blobs[path] if @blobs.key?(path)

    output, _, status = Open3.capture3("git", "cat-file", "blob", "#{@revision}:#{path}", chdir: @root, binmode: true)
    @blobs[path] = output.force_encoding(Encoding::UTF_8) if status.success?
  end

  def git(*args, allow_no_match: false)
    output, error, status = Open3.capture3("git", *args, chdir: @root)
    return output if status.success? || (allow_no_match && status.exitstatus == 1 && error.empty?)

    raise ArgumentError, "git #{args.first} failed: #{error.strip}"
  end

  def validate_run!(predictions)
    unless predictions.fetch("revision") == @revision && predictions.fetch("map_sha256") == @map_digest &&
           predictions.fetch("path_budget") == @budget &&
           predictions.fetch("model").is_a?(String) && !predictions.fetch("model").strip.empty? &&
           predictions.fetch("max_planner_tokens").is_a?(Integer) && predictions.fetch("max_planner_tokens").positive? &&
           predictions.fetch("cases").keys.sort == @cases.map { |entry| entry.fetch("id") }.sort
      raise ArgumentError, "recorded plans must match the revision, map, shared budget, model and case inventory"
    end
  end

  def validate_paths!(paths, id, arm)
    unless paths.is_a?(Array) && paths.size <= @budget && paths.uniq == paths &&
           paths.all? { |path| path.is_a?(String) && path.match?(%r{\A(?:app|lib|db|config)/[A-Za-z0-9_./-]+\z}) &&
             (path.split("/") & %w[. ..]).empty? }
      raise ArgumentError, "invalid or over-budget paths for #{id}/#{arm}"
    end
  end

  def totals(results, arm, predictions)
    rows = results.map { |entry| entry.fetch("arms").fetch(arm) }
    { "matched" => rows.sum { |row| row.fetch("matches") },
      "omitted" => rows.sum { |row| row.fetch("omitted").size },
      "outside_reference" => rows.sum { |row| row.fetch("outside_reference").size },
      "planner_tokens" => predictions ? rows.sum { |row| row.fetch("planner_tokens") } : nil }
  end
end
