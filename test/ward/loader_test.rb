require "test_helper"
require "ward/loader"

class LoaderTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("ward-loader")
    @config = Ward::Configuration.new
    @config.dir = @dir
    @config.bin = WardTest::FAKE_WARD
  end

  def teardown
    FileUtils.remove_entry(@dir) if File.directory?(@dir)
  end

  def loader
    Ward::Loader.new(@config)
  end

  def test_secrets_parses_json_object
    assert_equal({ "RESEND_API_KEY" => "fake-value-123" }, loader.secrets("secrets.main.code.production"))
  end

  def test_value_parses_path_and_value
    assert_equal "fake-value-123", loader.value("main:secrets.main.code.production.RESEND_API_KEY")
  end

  def test_non_zero_exit_raises_load_failed
    with_env("FAKE_WARD_STATUS" => "2", "FAKE_WARD_STDERR" => "fake ward failure") do
      assert_raises(Ward::LoadFailed) { loader.secrets("secrets.main.code.production") }
    end
  end

  def test_missing_key_maps_to_key_unavailable_naming_env_var
    stderr = "missing key for vault commons — 1 file(s) skipped — set WARD_KEY_COMMONS to the contents of your age key"

    with_env("FAKE_WARD_STATUS" => "2", "FAKE_WARD_STDERR" => stderr) do
      error = assert_raises(Ward::KeyUnavailable) { loader.secrets("secrets.commons.code.production") }

      assert_includes error.message, "commons"
      assert_includes error.message, "WARD_KEY_COMMONS"
    end
  end

  def test_invalid_stdout_raises_load_failed_without_echoing_stdout
    with_env("FAKE_WARD_STDOUT" => "{not json") do
      error = assert_raises(Ward::LoadFailed) { loader.secrets("secrets.main.code.production") }

      refute_includes error.message, "{not json"
    end
  end

  def test_empty_object_raises_load_failed
    with_env("FAKE_WARD_STDOUT" => "{}") do
      assert_raises(Ward::LoadFailed) { loader.secrets("secrets.main.code.production") }
    end
  end

  def test_keys_hash_injects_string_symbol_and_proc_into_subprocess_env
    dump = File.join(@dir, "ward-key-env")
    @config.keys = {
      "main" => "string-key",
      "commons" => :WARD_KEY_SOURCE,
      "extra" => -> { "proc-key" }
    }

    with_env("WARD_KEY_SOURCE" => "symbol-key", "FAKE_WARD_ENV_DUMP" => dump) do
      loader.secrets("secrets.main.code.production")
    end

    received = File.readlines(dump, chomp: true).to_h { |line| line.split("=", 2) }
    assert_equal "string-key", received["WARD_KEY_MAIN"]
    assert_equal "symbol-key", received["WARD_KEY_COMMONS"]
    assert_equal "proc-key", received["WARD_KEY_EXTRA"]
    refute ENV.key?("WARD_KEY_MAIN")
    refute ENV.key?("WARD_KEY_EXTRA")
  end

  def test_keys_hash_normalizes_vault_names_into_env_var_names
    # arrange
    dump = File.join(@dir, "ward-key-env")
    @config.keys = { "myfish::restricted" => "k1", "my-app.x" => "k2" }

    # act
    with_env("FAKE_WARD_ENV_DUMP" => dump) { loader.secrets("secrets.main.code.production") }

    # assert
    received = File.readlines(dump, chomp: true).to_h { |line| line.split("=", 2) }
    assert_equal "k1", received["WARD_KEY_MYFISH_RESTRICTED"]
    assert_equal "k2", received["WARD_KEY_MY_APP_X"]
  end

  def test_subprocess_always_receives_ward_ai_mode_zero
    # arrange
    dump = File.join(@dir, "ward-key-env")

    # act
    with_env("FAKE_WARD_ENV_DUMP" => dump, "AI_AGENT" => "1", "WARD_AI_MODE" => "1") do
      loader.secrets("secrets.main.code.production")
    end

    # assert
    assert_includes File.readlines(dump, chomp: true), "WARD_AI_MODE=0"
  end

  def test_missing_key_for_namespaced_vault_names_normalized_env_var
    # arrange
    stderr = "missing key for vault myfish::restricted"

    # act
    error = with_env("FAKE_WARD_STATUS" => "2", "FAKE_WARD_STDERR" => stderr) do
      assert_raises(Ward::KeyUnavailable) { loader.secrets("myfish::restricted:secrets.x") }
    end

    # assert
    assert_includes error.message, "WARD_KEY_MYFISH_RESTRICTED"
  end

  def test_identity_mismatch_on_secrets_raises_key_unavailable
    # arrange
    stderr = "error: identity did not match any of the recipients"

    # act
    error = with_env("FAKE_WARD_STATUS" => "1", "FAKE_WARD_STDERR" => stderr) do
      assert_raises(Ward::KeyUnavailable) { loader.secrets("myfish::restricted:secrets.x") }
    end

    # assert
    assert_includes error.message, "myfish::restricted:secrets.x"
    assert_includes error.message, "WARD_KEY_MYFISH_RESTRICTED"
    assert_includes error.message, "config.ward.keys"
  end

  def test_identity_mismatch_on_get_raises_key_unavailable
    # arrange
    stderr = "error: identity did not match any of the recipients"

    # act
    error = with_env("FAKE_WARD_STATUS" => "1", "FAKE_WARD_STDERR" => stderr) do
      assert_raises(Ward::KeyUnavailable) { loader.value("myfish::restricted:secrets.x.Y") }
    end

    # assert
    assert_includes error.message, "myfish::restricted:secrets.x.Y"
    assert_includes error.message, "WARD_KEY_MYFISH_RESTRICTED"
    assert_includes error.message, "config.ward.keys"
  end

  def test_restricted_vault_loads_with_token_from_real_ward
    # arrange
    project = WardTest.create_project
    output = WardTest.run_ward(project, "vault", "add", "main::restricted", ".ward/vaults/main::restricted")
    token = output[/WARD_KEY_MAIN_RESTRICTED=(\S+)/, 1]
    refute_nil token
    WardTest.run_ward(project, "set", "main::restricted:secrets.q.B", "2")
    Dir.glob(File.join(project, ".ward", "main::restricted.key")).each { |file| File.delete(file) }
    config = Ward::Configuration.new
    config.dir = project
    config.bin = WardTest.ward_bin
    config.keys = { "main::restricted" => token }

    # act
    result = with_env("WARD_KEY_MAIN_RESTRICTED" => nil) do
      Ward::Loader.new(config).secrets("main::restricted:secrets.q")
    end

    # assert
    assert_equal({ "B" => "2" }, result)
  end

  def test_binary_falls_back_to_executable_path_env
    @config.bin = nil

    with_env("WARD_EXECUTABLE_PATH" => WardTest::FAKE_WARD) do
      assert_equal({ "RESEND_API_KEY" => "fake-value-123" }, loader.secrets("secrets.main.code.production"))
    end
  end

  def test_dash_d_uses_ward_dir_when_config_dir_is_nil
    argv_log = File.join(@dir, "argv.log")
    wrapper = write_binary("ward-argv-wrapper", <<~SH)
      #!/bin/sh
      printf '%s\\n' "$@" > "#{argv_log}"
      exec "#{WardTest::FAKE_WARD}" "$@"
    SH
    @config.dir = nil
    @config.bin = nil

    with_env("WARD_DIR" => "/tmp/ward-project", "WARD_EXECUTABLE_PATH" => wrapper) do
      assert_equal({ "RESEND_API_KEY" => "fake-value-123" }, loader.secrets("secrets.main.code.production"))
    end

    argv = File.readlines(argv_log, chomp: true)
    assert_equal "/tmp/ward-project", argv[argv.index("-d") + 1]
  end

  def test_missing_binary_raises_binary_not_found
    @config.bin = File.join(@dir, "nao-existe")

    error = assert_raises(Ward::BinaryNotFound) { loader.secrets("secrets.main.code.production") }

    assert_includes error.message, "ward:install"
    assert_includes error.message, "nao-existe"
  end

  def test_foreign_binary_magic_raises_binary_mismatch
    @config.bin = write_binary("ward-foreign", foreign_magic + "not-my-os")

    error = assert_raises(Ward::BinaryMismatch) { loader.secrets("secrets.main.code.production") }

    assert_includes error.message, RUBY_PLATFORM
    assert_includes error.message, "ward:install"
  end

  def test_shebang_binary_is_accepted
    @config.bin = write_binary(
      "ward-script", "#!/bin/sh\nprintf '%s' '{\"RESEND_API_KEY\":\"script-value\"}'\n"
    )

    assert_equal({ "RESEND_API_KEY" => "script-value" }, loader.secrets("secrets.main.code.production"))
  end

  def test_verify_version_accepts_the_default_fake_ward
    # arrange
    # act
    result = loader.verify_version!

    # assert
    assert result
  end

  def test_verify_version_rejects_outdated_binary_naming_the_minimum
    # arrange
    # act
    error = with_env("FAKE_WARD_VERSION" => "0.3.2") do
      assert_raises(Ward::BinaryOutdated) { loader.verify_version! }
    end

    # assert
    assert_includes error.message, "0.3.2"
    assert_includes error.message, ">= #{Ward::WARD_MIN_VERSION}"
  end

  def test_verify_version_raises_mismatch_when_version_command_fails
    # arrange
    @config.bin = write_binary("ward-sem-version", "#!/bin/sh\nexit 3\n")

    # act
    # assert
    assert_raises(Ward::BinaryMismatch) { loader.verify_version! }
  end

  def test_verify_version_raises_mismatch_on_unparseable_output
    # arrange
    @config.bin = write_binary("ward-lixo", "#!/bin/sh\nprintf 'not a version\\n'\n")

    # act
    # assert
    assert_raises(Ward::BinaryMismatch) { loader.verify_version! }
  end

  def write_binary(name, content)
    path = File.join(@dir, name)
    File.binwrite(path, content)
    File.chmod(0o755, path)
    path
  end

  def foreign_magic
    RUBY_PLATFORM.match?(/darwin/) ? "\x7FELF".b : "\xFE\xED\xFA\xCF".b
  end
end
