return {
  mode = "additive",
  files = {
    ["/etc/archdevel-test/validated.conf"] = {
      content = "VALID_MARKER=ok\n",
      mode = "0640",
      validate_cmd = { "sh", "-c", "grep -q VALID_MARKER \"$1\"", "sh", "{path}" },
    },
    ["/etc/archdevel-test/blob.bin"] = {
      source = "files/blob.bin",
      mode = "0644",
    },
  },
}
