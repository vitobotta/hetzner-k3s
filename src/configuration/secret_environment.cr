# The secrets hetzner-k3s can take from outside the configuration file. Each one is resolved on its
# own: the value in the configuration file first, then a variable already set in the environment,
# then the `.env` file next to the configuration file. A blank value counts as unset at every step.
#
# HCLOUD_TOKEN is the exception for the first two steps: the variable wins over the file (see
# `Configuration::Main#hetzner_token`). The `.env` file still comes last for it.
#
# Values from `.env` are kept here and never copied into ENV, so they can never outrank the file or
# a variable that is really set.
module Configuration::SecretEnvironment
  FILE_NAME = ".env"

  KEYS = %w[
    HCLOUD_TOKEN
    HETZNER_IPS_TOKEN
    ROBOT_USER
    ROBOT_PASSWORD
    TAILSCALE_AUTH_KEY
    ETCD_S3_ENDPOINT
    ETCD_S3_REGION
    ETCD_S3_BUCKET
    ETCD_S3_ACCESS_KEY
    ETCD_S3_SECRET_KEY
  ]

  # Group and other permission bits, the same test ssh applies to a private key.
  SHARED_PERMISSION_BITS = 0o077

  LINE_PATTERN = /\A(?:export[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)[ \t]*=[ \t]*(.*)\z/

  # A quoted value, optionally followed by whitespace and a comment. Tried before the unquoted
  # form, so `KEY="a b" # note` does not keep its quotes.
  DOUBLE_QUOTED_PATTERN = /\A"((?:[^"\\]|\\.)*)"[ \t]*(?:#.*)?\z/
  SINGLE_QUOTED_PATTERN = /\A'([^']*)'[ \t]*(?:#.*)?\z/

  record Parsed, values : Hash(String, String), invalid_lines : Array(Int32)

  @@dot_env = {} of String => String
  @@dot_env_path : String? = nil

  # The configuration value when it is set, otherwise the variable, otherwise `.env`, otherwise "".
  def self.resolve(config_value : String, name : String) : String
    return config_value unless config_value.blank?

    fetch(name)
  end

  # The variable when it is set, otherwise `.env`, otherwise "".
  def self.fetch(name : String) : String
    from_environment(name) || from_dot_env(name) || ""
  end

  def self.from_environment(name : String) : String?
    ENV[name]?.try(&.strip).presence
  end

  def self.from_dot_env(name : String) : String?
    @@dot_env[name]?.try(&.strip).presence
  end

  # The `.env` file the last load read secrets from, nil when it read none.
  def self.dot_env_path : String?
    @@dot_env_path
  end

  # The keys read from `.env`, sorted.
  def self.dot_env_keys : Array(String)
    @@dot_env.keys.sort!
  end

  def self.path_for(configuration_file_path : String) : String
    File.join(File.dirname(File.expand_path(configuration_file_path)), FILE_NAME)
  end

  # Replaces whatever an earlier load kept, so each configuration only ever sees its own `.env`.
  # Prints the names it read, never the values.
  def self.load(configuration_file_path : String, output : IO = STDOUT) : Nil
    reset
    path = path_for(configuration_file_path)
    return unless File.file?(path)

    warn_if_shared(path, output)

    parsed = parse(File.read(path))

    parsed.invalid_lines.each do |line_number|
      output.puts "[Configuration] Ignoring line #{line_number} of #{path}: expected KEY=value"
    end

    @@dot_env = parsed.values.select { |name, _| KEYS.includes?(name) }
    return if @@dot_env.empty?

    @@dot_env_path = path
    output.puts "[Configuration] Read #{dot_env_keys.join(", ")} from #{path}"
  rescue ex : IO::Error | File::Error
    output.puts "[Configuration] Could not read #{path} (#{ex.message}), continuing without it"
  end

  # For specs.
  def self.values=(values : Hash(String, String))
    @@dot_env = values
    @@dot_env_path = values.empty? ? nil : "/specs/.env"
  end

  def self.reset : Nil
    @@dot_env = {} of String => String
    @@dot_env_path = nil
  end

  # `KEY=value` lines, with an optional `export ` prefix. Blank lines and lines starting with `#` are
  # skipped. A double or single quoted value is taken as is between the quotes (with `\"` and `\\`
  # unescaped inside double quotes) and may be followed by a comment; an unquoted value ends at
  # ` #`. A later line wins over an earlier one for the same key.
  def self.parse(content : String) : Parsed
    values = {} of String => String
    invalid_lines = [] of Int32

    content.each_line.with_index(1) do |raw_line, line_number|
      line = raw_line.strip
      next if line.empty? || line.starts_with?('#')

      match = LINE_PATTERN.match(line)

      unless match
        invalid_lines << line_number
        next
      end

      values[match[1]] = parse_value(match[2])
    end

    Parsed.new(values, invalid_lines)
  end

  private def self.parse_value(raw : String) : String
    value = raw.strip

    if match = DOUBLE_QUOTED_PATTERN.match(value)
      return match[1].gsub(/\\(["\\])/, "\\1")
    end

    if match = SINGLE_QUOTED_PATTERN.match(value)
      return match[1]
    end

    value.sub(/[ \t]+#.*\z/, "").strip
  end

  private def self.warn_if_shared(path : String, output : IO) : Nil
    mode = File.info(path).permissions.value
    return if mode & SHARED_PERMISSION_BITS == 0

    output.puts "[Configuration] Warning: #{path} can be read or changed by other users on this machine. " \
                "Restrict it with: chmod 600 #{path}"
  end
end
