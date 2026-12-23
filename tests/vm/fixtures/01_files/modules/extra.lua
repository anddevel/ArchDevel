return {
  files = {
    ["/etc/archdevel-test/inline.conf"] = {
      -- Intentionally set a source here that init.lua overrides with content
      -- to exercise v0.1.1 archdevel.merge file override behavior.
      source = "files/from_source.txt",
      mode = "0600",
    },
    ["/etc/archdevel-test/from-source.conf"] = {
      source = "files/from_source.txt",
      mode = "0644",
      on_change = {
        "echo source_changed >> /var/tmp/archdevel-test-hooks.log",
      },
    },
  },
  hooks = {
    post_apply = {
      "echo module_post >> /var/tmp/archdevel-test-hooks.log",
    },
  },
}
