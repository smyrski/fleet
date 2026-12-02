# typed: true

# The database-backed registry is built by the control plane (a Rails app) and loaded at
# boot via FLEET_BOOT_FILE; the brain worker references it behind a `defined?` guard.
class Fleet::Registry::ActiveRecordStore < Fleet::Registry::Store
  sig { params(url: String).returns(Fleet::Registry::ActiveRecordStore) }
  def self.connect(url); end
end
