return {
  mode = "additive",
  files = {
    ["/etc/archdevel-test/sym-target-test.conf"] = {
      content = "replaced-regular\n",
      mode = "0644",
    },
  },
}
