require "yaml"

# Finds the keys of a configuration file that no model reads.
#
# YAML::Serializable drops a key it does not know without a word, so a misspelled or misplaced
# setting silently keeps its default: `networking.ssh.use_ssh_agent` for `use_agent`, or an addon
# block one level too high. Every model keeps what it did not recognise (`yaml_unmapped`), and this
# walks the tree to report it with its full path.
#
# A key starting with `x-` is left out: it is the usual place to hang a YAML anchor that other
# parts of the file merge in (`x-pool-defaults: &pool`), and it is not a setting anybody mistyped.
module Configuration::UnknownKeys
  def unknown_keys(path : String = "") : Array(String)
    keys = yaml_unmapped.keys.reject(&.starts_with?("x-")).map { |key| path.empty? ? key : "#{path}.#{key}" }

    {% for ivar in @type.instance_vars %}
      {% unless ivar.name.stringify == "yaml_unmapped" %}
        %value = @{{ ivar.name }}
        %path = path.empty? ? {{ ivar.name.stringify }} : "#{path}.{{ ivar.name }}"

        if %value.responds_to?(:unknown_keys)
          keys.concat(%value.unknown_keys(%path))
        elsif %value.is_a?(Array)
          %value.each_with_index do |item, index|
            keys.concat(item.unknown_keys("#{%path}[#{index}]")) if item.responds_to?(:unknown_keys)
          end
        end
      {% end %}
    {% end %}

    keys
  end
end
