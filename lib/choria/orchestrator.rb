require 'English'
require 'openssl'

# choria-mcorpc-support < 2.28 (the only versions available for Ruby < 3.4)
# alters the default SSL parameters in place, while the openssl gem freezes
# them from 4.0 on: hand it an unfrozen copy.
# TODO: Remove when Ruby < 3.4 is no longer supported
mcorpc_version = Gem.loaded_specs['choria-mcorpc-support']&.version
if OpenSSL::SSL::SSLContext::DEFAULT_PARAMS.frozen? && (mcorpc_version.nil? || mcorpc_version < Gem::Version.new('2.28'))
  default_params = OpenSSL::SSL::SSLContext::DEFAULT_PARAMS.transform_values { |value| value.is_a?(String) ? value.dup : value }
  OpenSSL::SSL::SSLContext.send(:remove_const, :DEFAULT_PARAMS)
  OpenSSL::SSL::SSLContext.const_set(:DEFAULT_PARAMS, default_params)
end

require 'mcollective'

module Choria
  class Orchestrator
    class Error < StandardError; end
    class DiscoverError < Error; end

    module RpcResponse
      def sender
        self[:senderid]
      end

      def rpc_error?
        !rpc_success?
      end

      def rpc_success?
        [0, 1].include? self[:body][:statuscode]
      end

      def task_id
        self[:body][:data][:task_id]
      end
    end

    include MCollective::RPC

    attr_reader :logger

    def initialize(logger:)
      @logger = logger

      configfile ||= MCollective::Util.config_file_for_user
      MCollective::Config.instance.loadconfig(configfile)
    end

    def tasks_support
      @tasks_support ||= MCollective::Util::Choria.new.tasks_support
    end

    def run(task, targets: nil, targets_with_classes: nil, verbose: false)
      rpc_client.progress = verbose
      discover(targets: targets, targets_with_classes: targets_with_classes)
      raise DiscoverError, 'No requests sent, no nodes discovered' if rpc_client.discover.empty?

      task.run
    end

    def discover(targets: nil, targets_with_classes: nil)
      logger.debug "Targets: #{targets.nil? ? 'all' : targets}"
      targets&.each { |target| rpc_client.identity_filter target }

      unless targets_with_classes.nil?
        logger.debug "Filtering targets with classes: #{targets_with_classes}"
        targets_with_classes.each { |klass| rpc_client.class_filter klass }
      end

      logger.info 'Discovering targets…'
      rpc_client.discover
    end

    def rpc_client
      @rpc_client ||= rpcclient('bolt_tasks', options: {}).tap do |client|
        # The aggregated summaries are not used, and the average runtime one
        # logs a 'divided by 0' error each time no node responds.
        client.ddl.action_interface('task_status').delete(:aggregate)
      end
    end
  end
end
