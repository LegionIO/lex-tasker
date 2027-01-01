# frozen_string_literal: true

Sequel.migration do
  up do
    if database_type == :postgres
      run 'CREATE FUNCTION reject_task_insert() RETURNS trigger LANGUAGE plpgsql AS $$ ' \
          "BEGIN RAISE EXCEPTION 'task write rejected'; END; $$"
      run 'CREATE TRIGGER reject_task_insert BEFORE INSERT ON tasks FOR EACH ROW EXECUTE FUNCTION reject_task_insert()'
    else
      run "CREATE TRIGGER reject_task_insert BEFORE INSERT ON tasks BEGIN SELECT RAISE(FAIL, 'task write rejected'); END"
    end
  end

  down do
    run 'DROP TRIGGER IF EXISTS reject_task_insert'
    run 'DROP FUNCTION IF EXISTS reject_task_insert()' if database_type == :postgres
  end
end
