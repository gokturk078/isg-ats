import { useState } from 'react';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { expect, it } from 'vitest';
import { TaskAssigneePicker } from './TaskAssigneePicker';

const options = [
    { id: 'ayse', full_name: 'Ayşe Kaya', is_active: true },
    { id: 'mehmet', full_name: 'Mehmet Akın', is_active: true },
    { id: 'emre', full_name: 'Emre Can', is_active: false },
];

function EditAssignments({ initial = [] }: { initial?: string[] }) {
    const [selectedIds, setSelectedIds] = useState(initial);
    return <TaskAssigneePicker options={options} selectedIds={selectedIds} onChange={setSelectedIds} />;
}

it('keeps both selections when the search changes and removes only the unchecked person', async () => {
    const user = userEvent.setup();
    render(<EditAssignments />);
    const search = screen.getByRole('textbox', { name: 'Görevli ara' });

    await user.click(screen.getByRole('checkbox', { name: 'Ayşe Kaya' }));
    await user.type(search, 'mehmet');
    await user.click(screen.getByRole('checkbox', { name: 'Mehmet Akın' }));
    await user.clear(search);

    expect(screen.getByRole('checkbox', { name: 'Ayşe Kaya' })).toBeChecked();
    expect(screen.getByRole('checkbox', { name: 'Mehmet Akın' })).toBeChecked();
    await user.click(screen.getByRole('checkbox', { name: 'Ayşe Kaya' }));
    expect(screen.getByRole('checkbox', { name: 'Ayşe Kaya' })).not.toBeChecked();
    expect(screen.getByRole('checkbox', { name: 'Mehmet Akın' })).toBeChecked();
});

it('allows removal of an existing inactive assignee without allowing a new assignment to them', async () => {
    const user = userEvent.setup();
    render(<EditAssignments initial={['emre']} />);
    const inactive = screen.getByRole('checkbox', { name: 'Emre Can · Pasif' });

    expect(inactive).toBeChecked();
    await user.click(inactive);
    expect(inactive).not.toBeChecked();
    expect(inactive).toBeDisabled();
});
