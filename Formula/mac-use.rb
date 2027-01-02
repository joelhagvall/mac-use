class MacUse < Formula
  desc "Native browser and desktop automation CLIs for AI agents on macOS"
  homepage "https://github.com/joelhagvall/mac-use"
  url "https://github.com/joelhagvall/mac-use/releases/download/v0.1.30/mac-use-v0.1.30.tar.gz"
  sha256 "4ff03c0f0149c8e26f7c4aa47abcedecee2c3305d77765cdeba9b23b2a4205f0"
  license "MIT"
  head "https://github.com/joelhagvall/mac-use.git", branch: "main"

  depends_on macos: :sequoia

  def install
    ENV["BUILD_DIR"] = buildpath/"build"
    ENV["BIN_DIR"] = bin
    ENV["SHARE_DIR"] = pkgshare
    ENV["MAC_USE_VERSION"] = version.to_s unless head?
    ENV["INSTALL"] = "1"
    system "bash", "build.sh"
  end

  def caveats
    <<~EOS
      One-time macOS permissions (see SETUP.md):
        1. Safari -> Settings -> Developer -> Allow JavaScript from Apple Events
        2. Run `safari-ctl tabs --tsv` once and click Allow for Automation
        3. Run `mac-ax-ctl doctor` and grant Accessibility if trusted is false
    EOS
  end

  test do
    ENV["SAFARI_CTL_NO_DAEMON"] = "1"
    ENV["MAC_AX_CTL_NO_DAEMON"] = "1"
    %w[safari-ctl chrome-ctl mac-ax-ctl clip-ctl mac-files-ctl mac-apps-ctl mac-notify mac-use-mcp].each do |tool|
      assert_match(/#{Regexp.escape(tool)}/i, shell_output("#{bin}/#{tool} --help 2>&1"))
      ver = JSON.parse(shell_output("#{bin}/#{tool} --version"))
      assert_equal true, ver["ok"]
      assert_equal tool, ver["tool"]
      assert_equal version.to_s, ver["version"] unless head?
    end
    assert_path_exists pkgshare/"safari-runtime.js"
    assert_path_exists pkgshare/"safari-ctld"
    assert_path_exists pkgshare/"mac-ax-ctld"
    status = JSON.parse(shell_output("#{bin}/chrome-ctl --port 1 status"))
    assert_equal false, status["running"]
  end
end
