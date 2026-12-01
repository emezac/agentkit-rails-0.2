# frozen_string_literal: true

require "rspec/core/rake_task"
require "digest"
require "fileutils"
require "json"
require "open3"
require "rubygems/installer"
require "tmpdir"

RSpec::Core::RakeTask.new(:spec)

# Make engine diagnostics/evaluation runnable from this repository as well as
# from a host application's `rails` command.
task :environment do
  ENV["RAILS_ENV"] ||= "test"
  require_relative "spec/dummy/config/environment"
end
load File.expand_path("lib/agentkit/tasks/agentkit.rake", __dir__)

desc "Run the reproducible AgentKit verification suite"
task verify: ["quality:verify_behavior_map", "quality:incidents", :spec] do
  ruby_files = Dir["{app,lib,spec,db,tools}/**/*.rb"]
  failures = ruby_files.reject { |file| system(RbConfig.ruby, "-c", file, out: File::NULL) }
  abort "Syntax failures: #{failures.join(', ')}" if failures.any?
end

namespace :quality do
  desc "List mapped repository behaviors, optionally searching by term"
  task :behaviors, [:query] do |_task, args|
    require_relative "tools/behavior_map"
    map = BehaviorMap.new(root: __dir__)
    rows = args[:query] ? map.find(args[:query]).map { |row| row.slice("id", "title", "summary") } : map.overview
    puts JSON.pretty_generate(rows)
  end

  desc "Show verified code anchors, shared state and regression specs for a behavior ID"
  task :behavior, [:id] do |_task, args|
    require_relative "tools/behavior_map"
    puts JSON.pretty_generate(BehaviorMap.new(root: __dir__).describe(args[:id]))
  end

  desc "Check that every behavior-map anchor still resolves to the reviewed source"
  task :verify_behavior_map do
    require_relative "tools/behavior_map"
    issues = BehaviorMap.new(root: __dir__).verify
    if issues.empty?
      puts "Behavior map verified."
    else
      warn JSON.pretty_generate(issues)
      abort "Review unavailable behavior-map anchors."
    end
  end

  desc "Export paired behavior-localization requests without the reference answers"
  task :behavior_cases, [:arm] do |_task, args|
    require_relative "tools/behavior_pilot"
    puts JSON.pretty_generate(BehaviorPilot.new(root: __dir__).inputs(arm: args[:arm] || "baseline"))
  end

  desc "Score offline behavior retrieval or paired planner results (PREDICTIONS=path.json)"
  task :behavior_eval do
    require_relative "tools/behavior_pilot"
    predictions = JSON.parse(File.read(ENV.fetch("PREDICTIONS"))) if ENV["PREDICTIONS"]
    puts JSON.pretty_generate(BehaviorPilot.new(root: __dir__).run(predictions: predictions))
  end

  desc "Run critical incident regressions three times and report outcomes, latency and provider cost"
  task :incidents do
    require_relative "spec/support/incident_regressions"
    report = IncidentRegressions.run
    puts JSON.pretty_generate(report)
    abort "Critical incident regression failed" unless report.fetch(:passed)
  end

  desc "Check the current diff and run explicitly selected behavior specs (BASE=HEAD SPEC='spec/...')"
  task :focused do
    base = ENV.fetch("BASE", "HEAD")
    git = lambda do |*args|
      output, error, status = Open3.capture3("git", *args)
      abort "git #{args.first} failed: #{error.strip}" unless status.success?
      output
    end

    git.call("rev-parse", "--verify", "#{base}^{commit}")
    sh "git", "diff", "--check", base, "--"
    changed = git.call("diff", "--name-only", "-z", "--diff-filter=ACMR", base, "--").split("\0")
    changed.concat(git.call("ls-files", "--others", "--exclude-standard", "-z").split("\0"))
    ruby_files = changed.uniq.select { |path| path.end_with?(".rb") && File.file?(path) }
    ruby_files.each { |path| sh RbConfig.ruby, "-c", "./#{path}" }

    specs = ENV.fetch("SPEC", "").split
    abort "Set SPEC to the behavior specs for the changed Ruby code" if ruby_files.any? && specs.empty?
    specs.each do |target|
      path = target.split(":", 2).first
      abort "Invalid spec target: #{target}" unless path.start_with?("spec/") &&
        path.end_with?("_spec.rb") && File.file?(path)
    end
    sh "bundle", "exec", "rspec", *specs unless specs.empty?
    puts "Focused quality check passed (#{ruby_files.size} Ruby files, #{specs.size} spec targets)."
  end
end

namespace :release do
  desc "Build the gem, SHA-256 checksum and SPDX SBOM, then verify local installation"
  task :artifacts do
    FileUtils.mkdir_p("pkg")
    %w[agentkit-rails agentkit-mcp].each do |name|
      gemspec = "#{name}.gemspec"
      spec = Gem::Specification.load(gemspec)
      abort "Cannot load #{gemspec}" unless spec

      artifact = File.expand_path("pkg/#{spec.full_name}.gem")
      sh "gem", "build", gemspec, "--output", artifact
      checksum = Digest::SHA256.file(artifact).hexdigest
      File.write("#{artifact}.sha256", "#{checksum}  #{File.basename(artifact)}\n")
      sbom = {
        spdxVersion: "SPDX-2.3", dataLicense: "CC0-1.0", SPDXID: "SPDXRef-DOCUMENT",
        name: spec.full_name,
        documentNamespace: "https://github.com/agentkit/agentkit-rails/sbom/#{spec.name}/#{spec.version}/#{checksum}",
        creationInfo: { created: Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
                        creators: ["Tool: agentkit-rails release:artifacts"] },
        packages: [{ SPDXID: "SPDXRef-Package-#{spec.name}", name: spec.name,
                     versionInfo: spec.version.to_s, downloadLocation: "NOASSERTION",
                     filesAnalyzed: false, licenseConcluded: spec.license || "NOASSERTION",
                     checksums: [{ algorithm: "SHA256", checksumValue: checksum }],
                     externalRefs: [{ referenceCategory: "PACKAGE-MANAGER",
                                      referenceType: "purl",
                                      referenceLocator: "pkg:gem/#{spec.name}@#{spec.version}" }] }]
      }
      File.write(File.expand_path("pkg/#{spec.full_name}.spdx.json"), JSON.pretty_generate(sbom) + "\n")

      Dir.mktmpdir("#{name}-release-install") do |install_dir|
        installed = Gem::Installer.at(artifact, install_dir: install_dir,
                                                ignore_dependencies: true,
                                                wrappers: false).install
        abort "Installed artifact version mismatch" unless installed.version == spec.version
      end
      puts "Built and verified #{artifact}"
      puts "SHA256 #{checksum}"
    end
  end

  desc "Run the suite before producing verified release artifacts"
  task :verify do
    Rake::Task["verify"].invoke
    Rake::Task["release:artifacts"].invoke
  end
end

task default: :spec
