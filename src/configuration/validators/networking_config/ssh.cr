require "../../../hetzner/client"
require "../../../hetzner/ssh_key/find"
require "../../../util/ssh"
require "../../models/networking_config/ssh"

class Configuration::Validators::NetworkingConfig::SSH
  getter errors : Array(String)
  getter ssh : Configuration::Models::NetworkingConfig::SSH
  getter hetzner_client : Hetzner::Client?
  getter cluster_name : String?

  def initialize(@errors, @ssh, @hetzner_client = nil, @cluster_name = nil)
  end

  def validate
    validate_environment_keys
    validate_agent_conflict
    validate_port

    return unless validate_key_paths

    if ssh.using_existing_ssh_key?
      validate_existing_ssh_key(errors, hetzner_client)
    else
      validate_ssh_key_fingerprint(errors, hetzner_client, cluster_name)
    end
  end

  private def validate_environment_keys
    if Util::SSHKeyEnv.private_key? && !Util::SSHKeyEnv.valid_private_key_format?
      errors << "#{Util::SSHKeyEnv::PRIVATE_KEY_VAR} is set but does not contain an OpenSSH or PEM private key"
    end

    if Util::SSHKeyEnv.public_key? && !Util::SSHKeyEnv.valid_public_key_format?
      errors << "#{Util::SSHKeyEnv::PUBLIC_KEY_VAR} is set but does not contain a valid OpenSSH public key"
    end
  end

  private def validate_agent_conflict
    return unless ssh.use_agent && Util::SSHKeyEnv.private_key?

    errors << "use_agent is true, so #{Util::SSHKeyEnv::PRIVATE_KEY_VAR} would be ignored. Set use_agent to false or unset #{Util::SSHKeyEnv::PRIVATE_KEY_VAR}."
  end

  # The port goes into sshd's configuration and the firewall rule: out of range, the node is
  # created and can never be reached.
  private def validate_port
    return if ssh.port >= 1 && ssh.port <= 65_535

    errors << "networking.ssh.port must be between 1 and 65535 (given #{ssh.port})"
  end

  # With the agent the private key never leaves it and `-i` is not passed, so only the public
  # key, which is uploaded to Hetzner, has to be a file here.
  private def validate_key_paths : Bool
    validate_path(errors, ssh.private_key_path, "private") unless ssh.use_agent
    validate_path(errors, ssh.public_key_path, "public")
    true
  rescue ex : SshKeyEnvError
    errors << ex.message.to_s
    false
  end

  private def validate_path(errors, path, key_type)
    key = "networking.ssh.#{key_type}_key_path"

    return errors << "#{key}: there is no file at #{path}" unless File.exists?(path)
    errors << "#{key}: #{path} is a directory, not a #{key_type} key file" if File.directory?(path)
  end

  private def validate_ssh_key_fingerprint(errors, hetzner_client, cluster_name)
    return unless File.exists?(ssh.public_key_path)

    existing_ssh_key = find_existing_ssh_key(hetzner_client, cluster_name)
    return unless existing_ssh_key

    config_fingerprint = Util::SSH.calculate_fingerprint(ssh.public_key_path)

    if existing_ssh_key.fingerprint != config_fingerprint
      errors << "SSH key mismatch: the key '#{cluster_name}' already exists in Hetzner with a different fingerprint. Please use a different cluster name or update the SSH key in your configuration."
    end
  end

  private def validate_existing_ssh_key(errors, hetzner_client)
    unless File.exists?(ssh.public_key_path)
      errors << "public_key_path is required to validate the fingerprint of existing_ssh_key_name '#{ssh.existing_ssh_key_name}'"
      return
    end

    begin
      existing_ssh_key = Hetzner::SSHKey::Find.new(hetzner_client.not_nil!, ssh.existing_ssh_key_name, ssh.public_key_path).run
    rescue e
      errors << "Unable to verify existing SSH key '#{ssh.existing_ssh_key_name}': #{e.message}"
      return
    end

    unless existing_ssh_key
      errors << "The SSH key '#{ssh.existing_ssh_key_name}' specified in existing_ssh_key_name does not exist in Hetzner"
      return
    end

    unless existing_ssh_key.name == ssh.existing_ssh_key_name
      errors << "SSH key mismatch: the key '#{ssh.existing_ssh_key_name}' was not found by name in Hetzner. A key with the same fingerprint exists as '#{existing_ssh_key.name}', but existing_ssh_key_name must match the key name exactly."
      return
    end

    config_fingerprint = Util::SSH.calculate_fingerprint(ssh.public_key_path)

    if existing_ssh_key.fingerprint != config_fingerprint
      errors << "SSH key fingerprint mismatch: the existing key '#{ssh.existing_ssh_key_name}' in Hetzner has a different fingerprint than the local public key at '#{ssh.public_key_path}'. Please ensure the public_key_path points to the corresponding public key."
    end
  end

  private def find_existing_ssh_key(hetzner_client, cluster_name)
    return nil unless hetzner_client && cluster_name
    ssh_key_finder = Hetzner::SSHKey::Find.new(hetzner_client, cluster_name, ssh.public_key_path)
    ssh_key_finder.run
  rescue e
    nil
  end
end
