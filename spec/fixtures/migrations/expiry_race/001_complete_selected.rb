# frozen_string_literal: true

Sequel.migration do
  up do
    ids = self[:tasks].where(status: 'task.queued').order(:id).select_map(:id)
    raise ArgumentError, 'expiry fixture requires exactly two queued tasks' unless ids.length == 2

    run "CREATE TRIGGER complete_selected AFTER UPDATE ON tasks WHEN NEW.id = #{ids.first} AND NEW.status = 'task.expired' " \
        "BEGIN UPDATE tasks SET status = 'task.completed' WHERE id = #{ids.last}; END"
  end

  down do
    run 'DROP TRIGGER IF EXISTS complete_selected'
  end
end
