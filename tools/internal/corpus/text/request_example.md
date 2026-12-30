```yaml
- name: app
  kind: process.lua
  meta:
    type: bee.application
    application:
      api_version: 1
      lifetime: view
      title: Notes
      revision: '1'
      instance_policy: singleton
      menus: [bee.shell:apps_menu]
      capabilities:
      - capability: app.database
        parameters: {name: notes}
        reason: Keep the notes you write
      - capability: workspace.files.read
        parameters: {subpath: docs}
        reason: Show the documents in your docs folder
```