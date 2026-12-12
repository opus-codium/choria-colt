require 'choria/orchestrator'
require 'choria/orchestrator/task'

require 'active_support'
require 'active_support/core_ext/hash/indifferent_access'

def load_from_rpc_results_file(file)
  JSON.parse(File.read(File.join(__dir__, '..', 'fixtures/orchestrator/task/rpc_results', "#{file}.json"))).map(&:with_indifferent_access)
end

def load_from_rpc_responses_file(file)
  JSON.parse(File.read(File.join(__dir__, '..', 'fixtures/orchestrator/task/rpc_responses', "#{file}.json"))).map(&:with_indifferent_access)
end

RSpec.describe Choria::Orchestrator::Task do
  rpc_results_files = [
    '2022-04-07_15:08:40.968',
    '2022-04-07_15:08:42.286',
    '2022-04-07_15:08:43.640',
    '2022-04-07_15:08:43.646',
  ]
  let(:tasks_support) do
    tasks_support = double('tasks_support')
    allow(tasks_support).to receive(:validate_task_inputs) { [true, ''] }
    allow(tasks_support).to receive(:task_metadata) do
      {
        'metadata' => {
          'parameters' => {},
        },
      }
    end
    tasks_support
  end

  let(:orchestrator) do
    orchestrator = double('orchestrator')
    allow(orchestrator).to receive(:tasks_support) { tasks_support }
    allow(orchestrator).to receive(:logger) { Logger.new File::NULL }
    orchestrator
  end

  let(:task) { Choria::Orchestrator::Task.new(name: 'example', orchestrator: orchestrator) }

  context 'waiting the rpc results targeting 4 nodes' do
    let(:rpc_results) do
      rpc_results_files.map { |file| load_from_rpc_results_file file }
    end

    let(:dummy) { double('dummy') }

    it 'processes first result, all are running' do
      task.on_result { dummy.on_result }
      expect(dummy).to receive(:on_result).exactly(0).times
      task.send(:rpc_results=, rpc_results.shift)
    end

    it 'processes two first results, 3 targets are done' do
      task.on_result { dummy.on_result }
      expect(dummy).to receive(:on_result).exactly(3).times
      2.times { task.send(:rpc_results=, rpc_results.shift) }
    end

    it 'processes three first results, 4 targets are done' do
      task.on_result { dummy.on_result }
      expect(dummy).to receive(:on_result).exactly(4).times
      3.times { task.send(:rpc_results=, rpc_results.shift) }
    end

    it 'processes four first results, 4 targets are done' do
      task.on_result { dummy.on_result }
      expect(dummy).to receive(:on_result).exactly(4).times
      4.times { task.send(:rpc_results=, rpc_results.shift) }
    end
  end

  context 'waiting a task on nodes which stop responding' do
    let(:nodes) { %w[vm001.example.com vm002.example.com] }
    let(:stats) { double('stats') }
    let(:rpc_client) do
      rpc_client = double('rpc_client')
      allow(rpc_client).to receive(:discover) { nodes }
      allow(rpc_client).to receive(:stats) { stats }
      rpc_client
    end
    let(:task) { Choria::Orchestrator::Task.new(id: '0123456789abcdef0123456789abcdef', orchestrator: orchestrator) }

    def rpc_result(sender, exitcode)
      result = { sender: sender, statuscode: 0, statusmsg: 'OK', data: { exitcode: exitcode, stdout: '{}', stderr: '', runtime: 1 } }
      double('rpc_result', results: result)
    end

    # Each poll is described by the nodes which respond and their exit code (-1: still running)
    def stub_polls(*polls)
      requested_targets = []
      allow(rpc_client).to receive(:custom_request) do |_action, _args, targets, _filter|
        requested_targets << targets
        poll = polls.shift
        allow(stats).to receive(:noresponsefrom) { targets - poll.keys }
        poll.map { |sender, exitcode| rpc_result(sender, exitcode) }
      end
      requested_targets
    end

    before do
      allow(orchestrator).to receive(:rpc_client) { rpc_client }
      allow(task).to receive(:sleep)
    end

    it 'gives up on a node after too many unanswered status requests' do
      stub_polls({ 'vm001.example.com' => 0 }, {}, {})

      task.wait

      expect(task.results.map { |result| [result[:sender], result[:statuscode]] }).to eq [['vm001.example.com', 0], ['vm002.example.com', 5]]
      expect(task.results.last[:statusmsg]).to eq 'No response from node'
    end

    it 'keeps waiting a node which responds again' do
      stub_polls(
        { 'vm001.example.com' => 0 },
        {},
        { 'vm002.example.com' => -1 },
        {},
        {},
        { 'vm002.example.com' => 0 }
      )

      task.wait

      expect(task.results.map { |result| [result[:sender], result[:statuscode]] }).to eq [['vm001.example.com', 0], ['vm002.example.com', 0]]
    end

    it 'requests the status from the pending nodes only' do
      requested_targets = stub_polls({ 'vm001.example.com' => 0, 'vm002.example.com' => -1 }, { 'vm002.example.com' => 0 })

      task.wait

      expect(requested_targets).to eq [nodes, ['vm002.example.com']]
      expect(nodes).to eq %w[vm001.example.com vm002.example.com]
    end
  end

  context 'running a task on a node which does not respond' do
    let(:nodes) { %w[vm001.example.com vm002.example.com] }
    let(:stats) { double('stats') }
    let(:rpc_client) do
      rpc_client = double('rpc_client')
      allow(rpc_client).to receive(:discover) { nodes }
      allow(rpc_client).to receive(:stats) { stats }
      rpc_client
    end

    def rpc_response(sender)
      {
        senderid: sender,
        body: { statuscode: 0, statusmsg: 'OK', data: { task_id: '0123456789abcdef0123456789abcdef' } },
      }
    end

    before do
      allow(orchestrator).to receive(:rpc_client) { rpc_client }
      allow(tasks_support).to receive(:task_metadata) { { 'metadata' => { 'parameters' => {} }, 'files' => [] } }
    end

    it 'does not start the task on the node which left the download unanswered' do
      requests = []
      allow(rpc_client).to receive(:custom_request) do |action, _args, targets, _filter, &block|
        requests << [action, targets]
        responding_targets = targets - ['vm002.example.com']
        allow(stats).to receive(:noresponsefrom) { targets - responding_targets }
        responding_targets.each { |target| block.call rpc_response(target) }
      end

      task.run

      expect(requests).to eq [['download', nodes], ['run_no_wait', ['vm001.example.com']]]
      expect(task.results.map { |result| [result[:sender], result[:statuscode]] }).to eq [['vm002.example.com', 5]]
      expect(task.id).to eq '0123456789abcdef0123456789abcdef'
    end
  end

  context 'receiving RPC errors' do
    let(:dummy) { double('dummy') }

    it 'produces #results with errors' do
      task.on_result { dummy.on_result }
      expect(dummy).to receive(:on_result).exactly(8).times
      task.instance_variable_set :@pending_targets, []
      load_from_rpc_responses_file('errors').each do |rpc_response|
        task.send :process_rpc_response, rpc_response
      end
    end
  end
end
