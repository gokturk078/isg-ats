'use client';

import { useId, useState } from 'react';
import { Badge } from '@/components/ui/badge';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import type { Profile } from '@/types';

type AssigneeOption = Pick<Profile, 'id' | 'full_name' | 'title' | 'is_active'>;

export function TaskAssigneePicker({ options, selectedIds, onChange, disabled }: {
    options: AssigneeOption[];
    selectedIds: string[];
    onChange: (ids: string[]) => void;
    disabled?: boolean;
}) {
    const searchId = useId();
    const [search, setSearch] = useState('');
    const query = search.trim().toLocaleLowerCase('tr');
    const matchingOptions = options.filter((option) =>
        option.full_name.toLocaleLowerCase('tr').includes(query)
    );

    return (
        <fieldset className="space-y-2" disabled={disabled}>
            <legend className="text-sm font-medium">Görevliler</legend>
            {selectedIds.length > 0 && (
                <div className="flex flex-wrap gap-1">
                    {selectedIds.map((id) => (
                        <Badge key={id} variant="secondary">
                            {options.find((option) => option.id === id)?.full_name ?? 'Mevcut görevli'}
                        </Badge>
                    ))}
                </div>
            )}
            <Label htmlFor={searchId} className="sr-only">Görevli ara</Label>
            <Input id={searchId} placeholder="Görevli ara" value={search} onChange={(event) => setSearch(event.target.value)} />
            <div className="max-h-44 overflow-y-auto rounded-md border">
                {matchingOptions.length === 0 && <p className="px-3 py-2 text-sm text-muted-foreground">Görevli bulunamadı.</p>}
                {matchingOptions.map((option) => {
                    const checked = selectedIds.includes(option.id);
                    return (
                        <label key={option.id} className="flex min-h-11 items-center gap-2 px-3 text-sm hover:bg-muted">
                            <input
                                type="checkbox"
                                className="size-4 shrink-0 accent-primary"
                                checked={checked}
                                disabled={!option.is_active && !checked}
                                onChange={() => onChange(checked
                                    ? selectedIds.filter((id) => id !== option.id)
                                    : [...selectedIds, option.id])}
                            />
                            <span>{option.full_name}{option.is_active ? (option.title && ` · ${option.title}`) : ' · Pasif'}</span>
                        </label>
                    );
                })}
            </div>
        </fieldset>
    );
}
