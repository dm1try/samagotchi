# Bundle UI examples

## A chip in chi web's session bar

Something that holds for the whole session (a budget, a remote job) can be a chip of the bundle's own after the bar's sources, its card a text and up to 4 buttons: `ctx.chips` ([plugins.md](plugins.md#chips-ctxchips)). A `/deploy` that keeps one:

```ruby
chi.command("/deploy", "show or clear the deploy chip: /deploy, /deploy done", anytime: true) do |args, ctx|
  next "deploy: needs a chi with ctx.chips" unless ctx.respond_to?(:chips)
  next(ctx.chips.remove("deploy") ? "deploy: cleared" : "deploy: no chip") if args.strip == "done"
  ctx.chips.set("deploy", label: "deploy · running", state: :warn, at: Time.now, body: "Started **#{Time.now.strftime("%H:%M")}**.",
                          actions: [{ label: "Mark done", command: "/deploy done", primary: true }])
  "deploy: chip set"
end
```

In a test the chips are in memory: `bundle.command("/deploy")`, then `bundle.chips["deploy"]["label"]` is `"deploy · running"`. Live: `chi bundle install --dev .`, then `/deploy` in a chi web session; the chip shows (warn's look, `· now` ticking up), a tap opens its card, **Mark done** runs `/deploy done` (its reply in the conversation) and the chip goes. The same chip again writes nothing, so a hook may set it every time (`after_generation`, never `generation_progress`). Mark the manifest `requires_chi_next: ctx.chips` until a release has it.

## A panel with a form

A panel in chi web's info bar can show a command's answer: the manifest's `view:` names a private command of the bundle, and the panel draws its `ctx.reply` (rows, buttons, a form, a value shown once), for the owner only. A tiny to-do list (`spec/fixtures/todo_panel_bundle`, which chi's own specs run):

```yaml
# manifest.yml
panels:
  - { name: todo, slot: session_bar, label: to-do, title: To-do list, view: /todo }
```

```ruby
class Plugin
  def register(chi)
    chi.command("/todo", "the to-do list; /todo TEXT adds one", private: true,
                params: { text: { rest: true, max: 120, placeholder: "Something to do" } }) do |args, ctx|
      file = File.join(ctx.data_dir, "todo.txt")
      File.write(file, "#{args["text"]}\n", mode: "a") if args["text"]
      items = File.exist?(file) ? File.readlines(file, chomp: true).last(50) : []
      ctx.reply(body: "#{items.size} to do", rows: items.map { |item| { title: item } },
                actions: [{ label: "Add", command: "/todo", ask: ["text"], open: true, primary: true }])
    end
  end
end
```

`params:` declares the fields: typed as words in a terminal (`/todo buy milk`), sent by name from the panel's form (the Add button's `ask:`). `private: true` keeps the answer to whoever asked, and only a private command may return a reply. A view's command needs no field (here `text` is optional): opening the panel asks it with none, and never starts the session. In a test, `reply = bundle.command("/todo", values: { "text" => "milk" })`, then `reply.rows.last[:title]` is `"milk"`, and `bundle.panels(seen_by: :owner).first.view` is `"/todo"`. The rules and limits: [plugins.md, A reply](plugins.md#a-reply-ctxreply) and [Panels](plugins.md#panels).

