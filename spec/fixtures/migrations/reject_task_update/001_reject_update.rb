# frozen_string_literal: true

Sequel.migration do
  up do
    if database_type == :postgres
      run 'CREATE FUNCTION reject_task_update() RETURNS trigger LANGUAGE plpgsql AS $$ ' \
          "BEGIN RAISE EXCEPTION 'task update rejected'; END; $$"
      run 'CREATE TRIGGER reject_task_update BEFORE UPDATE ON tasks FOR EACH ROW EXECUTE FUNCTION reject_task_update()'
    else
      run "CREATE TRIGGER reject_task_update BEFORE UPDATE ON tasks BEGIN SELECT RAISE(FAIL, 'task update rejected'); END"
    end
  end

  down do
    run 'DROP TRIGGER IF EXISTS reject_task_update'
    run 'DROP FUNCTION IF EXISTS reject_task_update()' if database_type == :postgres
  end
end
