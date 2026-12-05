import type { Task } from '@/types';

export function taskAssigneeNames(task: Pick<Task, 'assignees'>) {
    return task.assignees.map(({ profile }) => profile?.full_name).filter(Boolean).join(', ');
}
