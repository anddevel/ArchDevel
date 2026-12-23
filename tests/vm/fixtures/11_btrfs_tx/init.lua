return {
  mode = "additive",
  files = {
    ["/etc/archdevel-test/btrfs-tx.conf"] = {
      content = "committed-in-btrfs-snapshot\n",
      mode = "0644",
    },
  },
}
