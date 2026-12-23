local extra = require("modules.extra")

return archdevel.merge(extra, {
  mode = "additive",
  files = {
    ["/etc/archdevel-test/inline.conf"] = {
      content = "inline-value=true\n",
      on_change = {
        "echo inline_changed >> /var/tmp/archdevel-test-hooks.log",
      },
    },
    ["/etc/archdevel-test/link.conf"] = {
      symlink = "/etc/archdevel-test/inline.conf",
      on_change = {
        "echo link_changed >> /var/tmp/archdevel-test-hooks.log",
      },
    },
  },
  hooks = {
    post_apply = {
      "echo post_apply >> /var/tmp/archdevel-test-hooks.log",
    },
  },
})
