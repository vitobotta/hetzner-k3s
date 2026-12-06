class Configuration::Validators::DatastoreConfig::Etcd
  PREFIX = "datastore.etcd"

  getter errors : Array(String)
  getter etcd : Configuration::Models::DatastoreConfig::Etcd

  def initialize(@errors, @etcd)
  end

  def validate_s3_settings : Nil
    return unless etcd.s3_enabled

    {
      "s3_endpoint"   => etcd.s3_endpoint_with_env_fallback,
      "s3_bucket"     => etcd.s3_bucket_with_env_fallback,
      "s3_access_key" => etcd.s3_access_key_with_env_fallback,
      "s3_secret_key" => etcd.s3_secret_key_with_env_fallback,
      "s3_region"     => etcd.s3_region_with_env_fallback,
    }.each do |key, value|
      errors << "#{PREFIX}.#{key} is required when etcd S3 snapshots are enabled" if value.empty?
    end

    folder = etcd.s3_folder
    return if folder.empty?

    errors << "#{PREFIX}.s3_folder must not start or end with a slash" if folder.starts_with?("/") || folder.ends_with?("/")
    errors << "#{PREFIX}.s3_folder must not contain consecutive slashes" if folder.includes?("//")
  end

  def validate_etcd_settings : Nil
    errors << "#{PREFIX}.snapshot_retention must be >= 0" if etcd.snapshot_retention < 0

    schedule = etcd.snapshot_schedule_cron.strip
    return if schedule.empty?

    # Five fields, or a descriptor such as @hourly or `@every 6h`. A single word used to pass,
    # and two spaces in a row used to count as an extra field.
    return if schedule.starts_with?("@") || schedule.split.size == 5

    errors << "#{PREFIX}.snapshot_schedule_cron must have exactly 5 fields (minute hour day month weekday), given \"#{etcd.snapshot_schedule_cron}\""
  end
end
