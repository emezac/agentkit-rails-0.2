# frozen_string_literal: true

require "digest"
require "json"
require "ripper"

# Repository maintenance tool. It needs neither Rails nor the AgentKit runtime.
class BehaviorMap
  FILE = "docs/data/behavior_map.json"

  attr_reader :behaviors

  def initialize(root:, definition: FILE)
    @root = File.realpath(root)
    @behaviors = JSON.parse(read_path(definition)).fetch("behaviors")
    raise ArgumentError, "duplicate behavior IDs" unless unique_ids?(@behaviors)

    @behaviors.each do |behavior|
      anchors = behavior.fetch("anchors")
      raise ArgumentError, "duplicate anchor IDs in #{behavior.fetch('id')}" unless unique_ids?(anchors)

      ids = anchors.map { |anchor| anchor.fetch("id") }
      behavior.fetch("state").each do |state|
        references = state.fetch("reads") + state.fetch("writes")
        raise ArgumentError, "unknown state anchor in #{behavior.fetch('id')}" unless (references - ids).empty?
      end
    end
  end

  def overview
    behaviors.map { |behavior| behavior.slice("id", "title", "summary") }
  end

  def find(query)
    terms = self.class.terms(query)
    behaviors.filter_map do |behavior|
      searchable = [behavior.fetch("id"), *behavior.fetch("terms")].join(" ")
      score = (terms & self.class.terms(searchable)).size
      [behavior, score] if score.positive?
    end.sort_by { |behavior, score| [-score, behavior.fetch("id")] }.map(&:first)
  end

  def describe(id, source: nil)
    behavior = behaviors.find { |entry| entry.fetch("id") == id }
    raise ArgumentError, "unknown behavior #{id.inspect}" unless behavior

    checked = behavior.fetch("anchors").map { |anchor| check(anchor, source: source) }
    valid, unavailable = checked.partition { |anchor| anchor.fetch("status") == "current" }
    ids = valid.map { |anchor| anchor.fetch("id") }
    state = behavior.fetch("state").map do |entry|
      entry.merge("reads" => entry.fetch("reads") & ids, "writes" => entry.fetch("writes") & ids)
    end
    behavior.except("terms").merge("anchors" => valid, "state" => state, "unavailable" => unavailable,
      "specs" => valid.filter_map { |anchor| "#{anchor.fetch('path')}:#{anchor.fetch('line')}" if anchor.key?("example") })
  end

  def verify
    behaviors.flat_map do |behavior|
      id = behavior.fetch("id")
      describe(id).fetch("unavailable").map { |anchor| anchor.merge("behavior" => id) }
    end
  end

  def self.terms(value)
    value.to_s.dup.force_encoding(Encoding::UTF_8).scrub.downcase.scan(/[[:alnum:]]{3,}/).uniq
  end

  private

  def unique_ids?(entries)
    ids = entries.map { |entry| entry.fetch("id") }
    ids.uniq.size == ids.size
  end

  def read_path(path)
    if !path.match?(%r{\A[A-Za-z0-9_./-]+\z}) || path.start_with?("/") || (path.split("/") & %w[. ..]).any?
      raise ArgumentError, "unsafe repository path #{path.inspect}"
    end

    resolved = File.realpath(File.join(@root, path))
    raise ArgumentError, "path outside the repository #{path.inspect}" unless resolved.start_with?("#{@root}/")

    File.read(resolved, encoding: "UTF-8")
  rescue Errno::ENOENT, Errno::ENOTDIR, Errno::EISDIR
    nil
  end

  def check(anchor, source:)
    path = anchor.fetch("path")
    content = source ? source.call(path) : read_path(path)
    return anchor.merge("status" => "missing_file") unless content
    return anchor.merge("status" => "invalid_encoding") unless content.valid_encoding?

    status, line, data = locate(anchor, content)
    return anchor.merge("status" => status) unless status == "resolved"

    digest = Digest::SHA256.hexdigest(data)
    status = digest == anchor["sha256"] ? "current" : "changed"
    anchor.merge("status" => status, "line" => line, "actual_sha256" => digest)
  end

  def locate(anchor, content)
    if anchor.key?("symbol")
      index = RubyIndex.new(content)
      return ["unparseable"] unless index.parsed?

      index.locate(anchor.fetch("symbol"))
    elsif anchor.key?("example")
      pattern = /\A\s*it\s+["']#{Regexp.escape(anchor.fetch('example'))}["'](?:\s|,)/
      lines = content.lines
      matches = lines.each_index.select { |index| pattern.match?(lines[index]) }
      return ["missing_example"] if matches.empty?
      return ["ambiguous_example"] if matches.size > 1

      ["resolved", matches.first + 1, content]
    else
      ["resolved", 1, content]
    end
  end

  class RubyIndex
    def initialize(content)
      @tree = Ripper.sexp(content)
      @methods = Hash.new { |hash, key| hash[key] = [] }
      visit(@tree, nil, false)
    end

    def parsed? = !@tree.nil?

    def locate(symbol)
      matches = @methods.fetch(symbol, [])
      return ["missing_symbol"] if matches.empty?
      return ["ambiguous_symbol"] if matches.size > 1

      token, definition = matches.first
      ["resolved", token.fetch(2).first, JSON.generate(without_locations(definition))]
    end

    private

    def visit(node, owner, singleton)
      return unless node.is_a?(Array)

      case node[0]
      when :class, :module
        name = constant(node[1])
        parent = name&.start_with?("::") ? nil : owner
        visit(node.last, [parent, name&.delete_prefix("::")].compact.join("::"), false) if name
      when :sclass
        visit(node[2], owner, true) if self_receiver?(node[1])
      when :def
        separator = singleton ? "." : "#"
        @methods["#{owner}#{separator}#{node[1][1]}"] << [node[1], node]
      when :defs
        @methods["#{owner}.#{node[3][1]}"] << [node[3], node] if self_receiver?(node[1])
      else
        node.each { |child| visit(child, owner, singleton) }
      end
    end

    def constant(node)
      case node&.first
      when :@const then node[1]
      when :const_ref, :var_ref then constant(node[1])
      when :top_const_ref then "::#{constant(node[1])}"
      when :const_path_ref
        parent, child = node.drop(1).map { |part| constant(part) }
        "#{parent}::#{child}" if parent && child
      end
    end

    def self_receiver?(node) = node&.first == :var_ref && node.dig(1, 0) == :@kw && node.dig(1, 1) == "self"

    def without_locations(node)
      return node unless node.is_a?(Array)
      return node.take(2) if node.first.is_a?(Symbol) && node.first.to_s.start_with?("@")

      node.map { |child| without_locations(child) }
    end
  end
end
