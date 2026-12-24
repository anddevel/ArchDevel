return {
    mode = "additive",
    files = {
        ["/etc/archdevel-test/btrfs-tx-bad.conf"] = {
            content = "btrfs-tx-should-rollback\n",
            mode = "0644",
            validate_cmd = { "false" },
        },
    },
}
