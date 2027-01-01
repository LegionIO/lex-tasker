# frozen_string_literal: true

Sequel.migration do
  up do
    create_table(:schedule_logs) do
      primary_key :id
      Integer :task_id
    end
    self[:schedule_logs].insert(task_id: self[:tasks].max(:id))
  end

  down do
    drop_table(:schedule_logs)
  end
end
