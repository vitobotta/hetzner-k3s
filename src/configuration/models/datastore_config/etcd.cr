require "yaml"
require "uri"
require "../../secret_environment"
require "../../unknown_keys"

class Configuration::Models::DatastoreConfig::Etcd
  include YAML::Serializable
  include YAML::Serializable::Unmapped
  include Configuration::UnknownKeys

  getter snapshot_retention : Int64 = 24
  # The same value as the initializer below: this one applies when the `etcd:` block is there
  # without the key, and it used to be "0.hourly", which is not a cron expression.
  getter snapshot_schedule_cron : String = "0 * * * *"

  getter s3_enabled : Bool = false
  getter s3_endpoint : String = ""
  getter s3_region : String = ""
  getter s3_bucket : String = ""
  getter s3_folder : String = ""
  getter s3_access_key : String = ""
  getter s3_secret_key : String = ""
  getter s3_force_path_style : Bool = false

  def initialize(
    @snapshot_retention : Int64 = 24,
    @snapshot_schedule_cron : String = "0 * * * *",
    @s3_enabled : Bool = false,
    @s3_endpoint : String = "",
    @s3_region : String = "",
    @s3_bucket : String = "",
    @s3_folder : String = "",
    @s3_access_key : String = "",
    @s3_secret_key : String = "",
    @s3_force_path_style : Bool = false
  )
  end

  def s3_access_key_with_env_fallback : String
    Configuration::SecretEnvironment.resolve(s3_access_key, "ETCD_S3_ACCESS_KEY")
  end

  def s3_secret_key_with_env_fallback : String
    Configuration::SecretEnvironment.resolve(s3_secret_key, "ETCD_S3_SECRET_KEY")
  end

  def s3_endpoint_with_env_fallback : String
    endpoint = Configuration::SecretEnvironment.resolve(s3_endpoint, "ETCD_S3_ENDPOINT")
    extract_hostname_from_url(endpoint)
  end

  # k3s takes `host[:port]`, so the scheme of a full URL goes and its port stays: without the
  # port, `https://minio.example.com:9000` made k3s talk to port 443.
  private def extract_hostname_from_url(url : String) : String
    return url unless url.includes?("://")

    uri = URI.parse(url)
    host = uri.host
    return url unless host

    uri.port ? "#{host}:#{uri.port}" : host
  rescue URI::Error
    url
  end

  def s3_region_with_env_fallback : String
    Configuration::SecretEnvironment.resolve(s3_region, "ETCD_S3_REGION")
  end

  def s3_bucket_with_env_fallback : String
    Configuration::SecretEnvironment.resolve(s3_bucket, "ETCD_S3_BUCKET")
  end

  def s3_configured? : Bool
    return false unless s3_enabled

    endpoint = s3_endpoint_with_env_fallback
    bucket = s3_bucket_with_env_fallback
    access_key = s3_access_key_with_env_fallback
    secret_key = s3_secret_key_with_env_fallback

    !endpoint.empty? && !bucket.empty? && !access_key.empty? && !secret_key.empty?
  end

  def generate_etcd_args : String
    args = [] of String

    if snapshot_retention > 0
      args << "--etcd-snapshot-retention=#{snapshot_retention}"
    end

    unless snapshot_schedule_cron.empty?
      args << "--etcd-snapshot-schedule-cron='#{snapshot_schedule_cron}'"
    end

    if s3_configured?
      args << "--etcd-s3"
      args << "--etcd-s3-endpoint=#{shell_word(s3_endpoint_with_env_fallback)}"
      args << "--etcd-s3-region=#{shell_word(s3_region_with_env_fallback)}"
      args << "--etcd-s3-bucket=#{shell_word(s3_bucket_with_env_fallback)}"
      args << "--etcd-s3-access-key=#{shell_word(s3_access_key_with_env_fallback)}"
      args << "--etcd-s3-secret-key=#{shell_word(s3_secret_key_with_env_fallback)}"

      if s3_force_path_style
        args << "--etcd-s3-bucket-lookup-type=path"
      end

      unless s3_folder.empty?
        args << "--etcd-s3-folder=#{shell_word(s3_folder)}"
      end
    end

    args.join(" ")
  end

  # These land on a command line in the install script, which runs as root. A value made of
  # ordinary characters is passed as it is, so the rendered script does not change for it; anything
  # else (a space, `$`, `;`, `&`, a quote) is single quoted so it stays one argument.
  private def shell_word(value : String) : String
    return value if value.matches?(/\A[A-Za-z0-9_@%+=:,.\/-]+\z/)

    "'#{value.gsub("'", "'\\''")}'"
  end
end
