# Copy into your tap as Casks/codex-switchboard.rb.
# Replace the example origin and checksum with the public, notarized release.
cask "codex-switchboard" do
  version "0.2.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://downloads.example.com/codex-switchboard/#{version}/Codex-Switchboard-#{version}-universal.dmg"
  name "Codex Switchboard"
  desc "Native Codex profile, quota, and API gateway manager"
  homepage "https://downloads.example.com/codex-switchboard/"

  depends_on macos: ">= :sonoma"

  app "Codex Switchboard.app"
  binary "#{appdir}/Codex Switchboard.app/Contents/Helpers/codex-switchboard"
end
