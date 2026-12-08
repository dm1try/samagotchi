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
