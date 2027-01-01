# frozen_string_literal: true

Sequel.migration do
  up do
    ids = self[:tasks].where(status: 'task.queued').order(:id).select_map(:id)
    raise ArgumentError, 'expiry fixture requires exactly two queued tasks' unless ids.length == 2

    if database_type == :postgres
      run 'CREATE FUNCTION complete_selected() RETURNS trigger LANGUAGE plpgsql AS $$ ' \
          "BEGIN UPDATE tasks SET status = 'task.completed' WHERE id = #{ids.last}; RETURN NEW; END; $$"
      run 'CREATE TRIGGER complete_selected AFTER UPDATE ON tasks FOR EACH ROW ' \
          "WHEN (NEW.id = #{ids.first} AND NEW.status = 'task.expired') EXECUTE FUNCTION complete_selected()"
    else
      run "CREATE TRIGGER complete_selected AFTER UPDATE ON tasks WHEN NEW.id = #{ids.first} AND NEW.status = 'task.expired' " \
          "BEGIN UPDATE tasks SET status = 'task.completed' WHERE id = #{ids.last}; END"
    end
  end

  down do
    run 'DROP TRIGGER IF EXISTS complete_selected'
    run 'DROP FUNCTION IF EXISTS complete_selected()' if database_type == :postgres
  end
end
