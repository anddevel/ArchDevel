return {
  mode = "additive",
  files = {
    ["/etc/archdevel-test/conflict.conf"] = {
      content = "declared-v1\n",
      mode = "0644",
      on_change = {
        "echo conflict_changed >> /var/tmp/archdevel-test-conflict-hooks.log",
      },
    },
  },
}
