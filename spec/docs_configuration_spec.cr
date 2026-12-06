require "./routing_spec_helper"

# The configuration samples in the docs are what people copy. A key in the wrong place is ignored
# without an error (`cluster_cidr` at the top level, `cluster_autoscaler` outside `addons`), so
# the samples are read with the real models here.
module DocsConfigurationSpec
  FILES = Dir.glob(File.join(__DIR__, "..", "docs", "*.md")).sort + [File.join(__DIR__, "..", "README.md")]

  # Top-level keys of other tools' files that the docs show as YAML too.
  FOREIGN = %w(apiVersion kind services version image persistence defaultSettings controller global)

  def self.root_keys : Array(String)
    {{ Configuration::Main.instance_vars.map { |ivar| (field = ivar.annotation(YAML::Field)) && field[:key] ? field[:key] : ivar.name.stringify } }}
  end

  # Keys that exist one level down, under `addons`, `networking` or `datastore`. A sample that
  # starts at one of them shows it in a place where it is ignored.
  def self.nested_keys : Array(String)
    {{ (Configuration::Models::Addons.instance_vars + Configuration::Models::Networking.instance_vars + Configuration::Models::Datastore.instance_vars).map(&.name.stringify).reject { |name| name == "yaml_unmapped" } }}
  end

  # Every YAML block of a file, with the line it starts at.
  def self.blocks(path : String) : Array(Tuple(Int32, String))
    found = [] of Tuple(Int32, String)
    start = nil
    buffer = [] of String

    File.read_lines(path).each_with_index do |line, index|
      if start.nil?
        start = index + 2 if line.strip.starts_with?("```yaml")
      elsif line.strip == "```"
        found << {start, buffer.join("\n")}
        start = nil
        buffer.clear
      else
        buffer << line
      end
    end

    found
  end

  # A sample with its commented settings switched on, one line at a time: `# key: value` and
  # `# - item` lose their `# `. Prose in a comment has no such shape and stays a comment.
  def self.uncommented(yaml : String) : String
    yaml.lines.map { |line| line.sub(/\A(\s*)# ?(?=\s*(- )?[a-z_]+:( |\z))/, "\\1") }.join("\n")
  end

  def self.mapping(yaml : String) : Hash(YAML::Any, YAML::Any)?
    YAML.parse(yaml).as_h?
  rescue YAML::ParseException
    nil
  end

  def self.name(path : String, line : Int32) : String
    "#{File.basename(path)}:#{line}"
  end
end

describe "configuration samples in the docs" do
  it "use only settings the tool reads, in the place it reads them" do
    complete = 0
    problems = [] of String

    DocsConfigurationSpec::FILES.each do |path|
      DocsConfigurationSpec.blocks(path).each do |line, yaml|
        next unless yaml.includes?("cluster_name:") && yaml.includes?("masters_pool:")

        complete += 1
        # Commented settings are part of the sample: read them as if they were switched on.
        [yaml, DocsConfigurationSpec.uncommented(yaml)].each do |variant|
          begin
            unknown = Configuration::Main.from_yaml(variant).unknown_keys
            problems << "#{DocsConfigurationSpec.name(path, line)}: #{unknown.join(", ")}" unless unknown.empty?
          rescue ex : YAML::ParseException
            # The second variant is a guess at what uncommenting gives, and may not parse.
            problems << "#{DocsConfigurationSpec.name(path, line)}: #{ex.message}"
          end
        end
      end
    end

    problems.uniq.should be_empty
    complete.should be >= 4
  end

  it "start partial samples at a key that exists at the top level" do
    known = DocsConfigurationSpec.root_keys
    nested = DocsConfigurationSpec.nested_keys - known
    problems = [] of String

    DocsConfigurationSpec::FILES.each do |path|
      DocsConfigurationSpec.blocks(path).each do |line, yaml|
        mapping = DocsConfigurationSpec.mapping(yaml)
        next unless mapping

        keys = mapping.keys.compact_map(&.as_s?)
        next if keys.any? { |key| DocsConfigurationSpec::FOREIGN.includes?(key) }
        # A block with no key of the tool at all is some other file, a Helm values file for example.
        next unless keys.any? { |key| known.includes?(key) || nested.includes?(key) }

        unknown = keys - known
        problems << "#{DocsConfigurationSpec.name(path, line)}: #{unknown.join(", ")}" unless unknown.empty?
      end
    end

    problems.should be_empty
  end
end
