# Shared Fastfile DSL/action replacements. No commands or API calls execute.
require "minitest/autorun"
require "shellwords"

module UI
  def self.user_error!(message)
    raise ArgumentError, message
  end

  def self.message(_message); end
  def self.success(_message); end
  def self.important(_message); end
end

module FastlaneCore
  module Helper
    class << self
      attr_accessor :test_mac
    end

    def self.mac?
      test_mac
    end
  end
end

module SharedValues
  MATCH_PROVISIONING_PROFILE_MAPPING = :profiles
end

class FastfileHarness
  attr_reader :actions
  attr_accessor :test_ci, :api_key_failure

  def initialize
    @actions = []
    @hooks = {}
    @test_ci = false
    path = File.expand_path("../../fastlane/Fastfile", __dir__)
    instance_eval(File.read(path), path)
  end

  def default_platform(_platform); end
  def desc(_description); end
  def platform(_platform, &block)
    instance_exec(&block)
  end

  def lane(name, &block)
    define_singleton_method(name) do
      previous_lane = @current_lane
      @current_lane = name
      result = instance_exec(&block)
      @current_lane = previous_lane
      result
    end
  end
  alias private_lane lane

  def before_all(&block)
    @hooks[:before] = block
  end

  def after_all(&block)
    @hooks[:after] = block
  end

  def error(&block)
    @hooks[:error] = block
  end

  def run_lane(name)
    @current_lane = name
    instance_exec(name, {}, &@hooks.fetch(:before))
    public_send(name)
    instance_exec(name, {}, &@hooks.fetch(:after))
  rescue StandardError => exception
    instance_exec(@current_lane, exception, {}, &@hooks.fetch(:error))
    raise
  end

  def is_ci
    test_ci
  end

  def lane_context
    { SharedValues::MATCH_PROVISIONING_PROFILE_MAPPING => {
      "org.siloserver.silo" => "app-profile",
      "org.siloserver.silo.NotificationService" => "notifications-profile",
      "org.siloserver.silo.DownloadsActivity" => "activity-profile",
      "org.siloserver.silo.topshelf" => "topshelf-profile"
    } }
  end

  def sh(*args)
    @actions << [:sh, args]
    ""
  end

  def setup_ci
    @actions << [:setup_ci, {}]
  end

  def app_store_connect_api_key(**options)
    @actions << [:api_key, options]
    raise api_key_failure if api_key_failure
    { test_key: true }
  end

  %i[match build_app update_code_signing_settings xcodebuild delete_keychain].each do |action|
    define_method(action) do |**options|
      @actions << [action, options]
    end
  end

  def latest_testflight_build_number(**options)
    @actions << [:latest_build, options]
    41
  end

  def upload_to_testflight(**options)
    @actions << [:testflight, options]
  end
end

# Runs each test with only the release settings below in the environment.
class FastlaneLaneTest < Minitest::Test
  ENV_KEYS = %w[
    MARKETING_VERSION BUILD_NUMBER TEAM_ID SILO_SOURCE_PACKAGES_PATH
    SILO_DEFER_TESTFLIGHT_DISTRIBUTION TESTFLIGHT_DISTRIBUTION
    TESTFLIGHT_INTERNAL_GROUPS TESTFLIGHT_EXTERNAL_GROUPS
    TESTFLIGHT_NOTIFY_EXTERNAL_TESTERS TESTFLIGHT_CHANGELOG SILO_RELEASE_SOURCE_URL
    APP_STORE_CONNECT_API_KEY_KEY_ID APP_STORE_CONNECT_API_KEY_ISSUER_ID
    APP_STORE_CONNECT_API_KEY_KEY FL_ORIG_DEFAULT_KC FL_ORIG_KC_LIST FL_CI_KEYCHAIN_MANAGED
  ].freeze

  def setup
    @saved_env = ENV_KEYS.to_h { |key| [key, ENV[key]] }
    ENV_KEYS.each { |key| ENV.delete(key) }
    ENV.update(
      "MARKETING_VERSION" => "1.4.0", "BUILD_NUMBER" => "7", "TEAM_ID" => "TESTTEAM",
      "TESTFLIGHT_CHANGELOG" => "Test release",
      "APP_STORE_CONNECT_API_KEY_KEY_ID" => "TESTKEY",
      "APP_STORE_CONNECT_API_KEY_ISSUER_ID" => "test-issuer",
      "APP_STORE_CONNECT_API_KEY_KEY" => ["test-key"].pack("m0")
    )
    FastlaneCore::Helper.test_mac = false
    @lane = FastfileHarness.new
  end

  def teardown
    @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  private

  def action_options(name)
    @lane.actions.reverse.find { |action, _| action == name }.last
  end
end
