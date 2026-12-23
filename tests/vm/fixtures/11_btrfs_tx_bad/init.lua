return {
  mode = "additive",
  files = {
    ["/etc/archdevel-test/btrfs-tx-bad.conf"] = {
      content = "BROKEN_CONFIG\n",
      mode = "0644",
      validate_cmd = { "sh", "-c", "grep -q VALID_MARKER \"$1\"", "sh", "{path}" },
    },
  },
}
