# HOMELAB-96 (Phase 1.11f): the Raft snapshot timer on the vault nodes reads a snapshot and
# nothing else. sys/leader, which the job checks first, needs no token.
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
