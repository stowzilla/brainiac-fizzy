# frozen_string_literal: true

require_relative "test_helper"
require "sinatra/base"
require "rack/mock"
require "socket"
require_relative "../lib/brainiac/plugins/fizzy/cli"
require "stringio"

class TestDeployedEndpoint < Minitest::Test
  def setup
    Brainiac.reset_hooks!
    @app = Class.new(Sinatra::Base)
    Brainiac::Plugins::Fizzy.send(:setup_api_routes, @app)
  end

  def teardown
    Brainiac.reset_hooks!
  end

  def post(path)
    Rack::MockRequest.new(@app).post(path)
  end

  def test_emits_production_deployed_and_returns_closed_cards
    seen = nil
    Brainiac.on(:production_deployed) do |ctx|
      seen = ctx
      [{ number: 12, title: "Fix thing", url: "http://x/12", extra: "dropped" }]
    end

    res = post("/api/fizzy/deployed/marketplace")

    assert_equal 200, res.status
    body = JSON.parse(res.body)
    assert_equal "ok", body["status"]
    assert_equal "marketplace", body["project"]
    assert_equal [{ "number" => 12, "title" => "Fix thing", "url" => "http://x/12" }], body["closed_cards"]
    assert_equal "marketplace", seen[:project_key]
    assert_equal PROJECTS["marketplace"], seen[:project_config]
  end

  def test_no_cards_returns_empty_list
    Brainiac.on(:production_deployed) { |_ctx| [] }

    res = post("/api/fizzy/deployed/marketplace")

    assert_equal 200, res.status
    assert_empty JSON.parse(res.body)["closed_cards"]
  end

  def test_unknown_project_returns_not_found
    emitted = false
    Brainiac.on(:production_deployed) do |_ctx|
      emitted = true
      []
    end

    res = post("/api/fizzy/deployed/nope")

    assert_equal 404, res.status
    assert_match(/Unknown project/, JSON.parse(res.body)["error"])
    refute emitted
  end
end

class TestDeployedCli < Minitest::Test
  CLI = Brainiac::Plugins::Fizzy::Cli
  PROJECTS_PATH = File.join(TEST_BRAINIAC_DIR, "projects.json")
  CONFIG_PATH = File.join(TEST_BRAINIAC_DIR, "brainiac.json")

  def setup
    @root = File.realpath(Dir.mktmpdir("deployed-cli"))
    @repo = File.join(@root, "repo")
    FileUtils.mkdir_p(File.join(@repo, "sub", "dir"))
    system("git", "init", "-q", @repo, exception: true)
    system("git", "-C", @repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init", exception: true)
    @other = File.join(@root, "other")
    FileUtils.mkdir_p(@other)
    File.write(PROJECTS_PATH, JSON.generate(
                                "posh-nosh" => { "repo_path" => @repo },
                                "elsewhere" => { "repo_path" => @other }
                              ))
  end

  def teardown
    FileUtils.rm_rf(@root)
    FileUtils.rm_f([PROJECTS_PATH, CONFIG_PATH])
    @server&.close
    @thread&.kill
  end

  def resolve(dir) = CLI.send(:resolve_project_from_dir, dir)

  def test_resolves_repo_root
    assert_equal "posh-nosh", resolve(@repo)
  end

  def test_resolves_subdirectory
    assert_equal "posh-nosh", resolve(File.join(@repo, "sub", "dir"))
  end

  def test_resolves_symlinked_path
    link = File.join(@root, "link")
    File.symlink(@repo, link)

    assert_equal "posh-nosh", resolve(link)
  end

  def test_resolves_git_worktree_outside_repo
    wt = File.join(@root, "wt")
    system("git", "-C", @repo, "worktree", "add", "-q", "-b", "feat", wt, exception: true)

    assert_equal "posh-nosh", resolve(wt)
  end

  def test_unrelated_dir_resolves_to_nil
    assert_nil resolve(Dir.mktmpdir)
  end

  def test_other_project_dir
    assert_equal "elsewhere", resolve(@other)
  end

  # Minimal one-shot HTTP server returning the given status/body; records the request line.
  def start_server(status, body)
    @server = TCPServer.new("127.0.0.1", 0)
    @request_lines = []
    @thread = Thread.new do
      client = @server.accept
      @request_lines << client.gets
      while (line = client.gets) && line != "\r\n"; end
      client.write "HTTP/1.1 #{status}\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
      client.close
    end
    File.write(CONFIG_PATH, JSON.generate("server_url" => "http://127.0.0.1:#{@server.addr[1]}"))
  end

  def run_cli(*args, pwd: @repo)
    out = StringIO.new
    err = StringIO.new
    code = 0
    old = [$stdout, $stderr]
    $stdout = out
    $stderr = err
    begin
      Dir.chdir(pwd) { CLI.run(["deployed", *args]) }
    rescue SystemExit => e
      code = e.status
    ensure
      $stdout, $stderr = old
    end
    [code, out.string, err.string]
  end

  def test_success_prints_closed_cards_and_uses_cwd_project
    start_server("200 OK", JSON.generate(status: "ok", project: "posh-nosh",
                                         closed_cards: [{ number: 5, title: "Hello", url: "u" }]))
    code, out, = run_cli(pwd: File.join(@repo, "sub"))

    assert_equal 0, code
    assert_match(/Closed 1 UAT card/, out)
    assert_match(/#5 Hello/, out)
    @thread.join(2)

    assert_match(%r{POST /api/fizzy/deployed/posh-nosh }, @request_lines.first)
  end

  def test_explicit_project_and_no_cards
    start_server("200 OK", JSON.generate(status: "ok", project: "elsewhere", closed_cards: []))
    code, out, = run_cli("elsewhere")

    assert_equal 0, code
    assert_match(/No cards in UAT/, out)
    @thread.join(2)

    assert_match(%r{/api/fizzy/deployed/elsewhere }, @request_lines.first)
  end

  def test_server_error_exits_nonzero
    start_server("404 Not Found", JSON.generate(error: "Unknown project: zzz"))
    code, _, err = run_cli("zzz")

    assert_equal 1, code
    assert_match(/Unknown project: zzz/, err)
  end

  def test_unreachable_server_exits_nonzero
    probe = TCPServer.new("127.0.0.1", 0)
    port = probe.addr[1]
    probe.close
    File.write(CONFIG_PATH, JSON.generate("server_url" => "http://127.0.0.1:#{port}"))
    code, _, err = run_cli("posh-nosh")

    assert_equal 1, code
    assert_match(/Could not reach server/, err)
  end

  def test_unresolvable_project_exits_nonzero
    code, _, err = run_cli(pwd: Dir.mktmpdir)

    assert_equal 1, code
    assert_match(/Could not determine project/, err)
  end
end
