return {
    mode = "additive",
    files = {
        ["/etc/archdevel-test/btrfs-tx.conf"] = {
            content = "btrfs-tx-ok\n",
            mode = "0644",
        },
    },
}
