# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "../../tools/behavior_map"

RSpec.describe BehaviorMap do
  let(:source) do
    <<~RUBY
      module Example
        class Flow
          def run = :instance

          class << self
            def run
              "café"
            end
          end
        end
      end
    RUBY
  end

  around do |example|
    Dir.mktmpdir("agentkit-behavior-map") do |dir|
      @root = dir
      example.run
    end
  end

  def prepare(source)
    FileUtils.mkdir_p(File.join(@root, "lib"))
    write_source(source)
    _, _, definition = BehaviorMap::RubyIndex.new(source).locate("Example::Flow.run")
    anchor = { id: "run", path: "lib/example.rb", symbol: "Example::Flow.run", sha256: Digest::SHA256.hexdigest(definition) }
    File.write(File.join(@root, "map.json"), JSON.generate(behaviors: [
      { id: "demo", terms: ["revisión"], anchors: [anchor], state: [{ name: "result", reads: ["run"], writes: ["run"] }] }
    ]))
    described_class.new(root: @root, definition: "map.json")
  end

  def write_source(content)
    File.write(File.join(@root, "lib/example.rb"), content, encoding: "UTF-8")
  end

  it "resolves the exact method and preserves its fingerprint across line moves and unrelated edits" do
    map = prepare(source)
    expect(map.find("revisión".dup.force_encoding(Encoding::US_ASCII)).map { |row| row.fetch("id") }).to eq(["demo"])
    original = map.describe("demo").fetch("anchors").first.fetch("line")
    write_source("\n" + source.sub(":instance", ":different"))

    expect(map.verify).to be_empty
    expect(map.describe("demo").fetch("anchors").first.fetch("line")).to eq(original + 1)
  end

  it "withholds changed, missing, ambiguous and unparseable methods from the active state links" do
    map = prepare(source)
    variants = {
      "changed" => source.sub("café", "changed"),
      "missing_symbol" => source.sub("def run\n", "def old_run\n"),
      "ambiguous_symbol" => source.sub("def run\n", "def run = :other\n    def run\n"),
      "unparseable" => source + "def"
    }
    variants.each do |status, changed|
      write_source(changed)
      detail = map.describe("demo")
      expect(detail.fetch("anchors")).to be_empty
      expect(detail.fetch("state").first).to include("reads" => [], "writes" => [])
      expect(map.verify.first).to include("behavior" => "demo", "status" => status)
    end

    File.unlink(File.join(@root, "lib/example.rb"))
    expect(map.verify.first).to include("status" => "missing_file")
  end
end
