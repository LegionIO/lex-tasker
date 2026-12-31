# frozen_string_literal: true

Sequel.migration do
  up do
    run "CREATE TRIGGER reject_task_update BEFORE UPDATE ON tasks BEGIN SELECT RAISE(FAIL, 'task update rejected'); END"
  end

  down do
    run 'DROP TRIGGER IF EXISTS reject_task_update'
  end
end
