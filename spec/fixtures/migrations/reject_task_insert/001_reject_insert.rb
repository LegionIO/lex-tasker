# frozen_string_literal: true

Sequel.migration do
  up do
    run "CREATE TRIGGER reject_task_insert BEFORE INSERT ON tasks BEGIN SELECT RAISE(FAIL, 'task write rejected'); END"
  end

  down do
    run 'DROP TRIGGER IF EXISTS reject_task_insert'
  end
end
