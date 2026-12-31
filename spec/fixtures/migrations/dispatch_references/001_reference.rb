# frozen_string_literal: true

Sequel.migration do
  up do
    create_table(:task_dispatches) do
      primary_key :id
      Integer :task_id
    end
    self[:task_dispatches].insert(task_id: self[:tasker_delayed_dispatch_backups].get(:task_id))
  end

  down do
    drop_table(:task_dispatches)
  end
end
