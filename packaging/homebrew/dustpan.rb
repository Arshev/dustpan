cask "dustpan" do
  version "0.1.0"
  sha256 "95babbc6542f1051274964104a57a775cf46190ccc6447f18e53cb50475bd69f"

  url "https://github.com/Arshev/dustpan/releases/download/v#{version}/dustpan-#{version}.zip"
  name "dustpan"
  desc "Disk cleaner for developers: stale worktrees, orphan databases, build caches"
  homepage "https://arshev.github.io/dustpan/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sonoma

  app "dustpan.app"

  uninstall launchctl: "io.github.arshev.dustpan.space-watch"

  zap trash: [
    "~/Library/Caches/io.github.arshev.dustpan",
    "~/Library/Preferences/io.github.arshev.dustpan.plist",
    "~/Library/Saved Application State/io.github.arshev.dustpan.savedState",
  ]
end
