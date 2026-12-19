import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { createScheduler } from '../foregroundRefresh.ts';

vi.mock('@/lib/userstate.ts', () => ({}));
vi.mock('@/stores/account.ts', () => ({}));
vi.mock('@/stores/transactionCategory.ts', () => ({}));
vi.mock('@/stores/transactionTag.ts', () => ({}));
vi.mock('@/stores/transaction.ts', () => ({}));
vi.mock('@/stores/overview.ts', () => ({}));
vi.mock('@/stores/statistics.ts', () => ({}));

beforeEach(() => { vi.useFakeTimers(); });
afterEach(() => { vi.useRealTimers(); });

it('coalesces requests into one trailing run at 12 seconds', async () => {
    const run = vi.fn(async () => {});
    const scheduler = createScheduler(() => true, run);
    scheduler.request();
    scheduler.request();
    scheduler.request();
    await vi.advanceTimersByTimeAsync(11999);
    expect(run).toHaveBeenCalledTimes(1);
    await vi.advanceTimersByTimeAsync(12001);
    expect(run).toHaveBeenCalledTimes(2);
});

it('never overlaps a slow request', async () => {
    let release!: () => void;
    const run = vi.fn(() => new Promise<void>(resolve => { release = resolve; }));
    const scheduler = createScheduler(() => true, run);
    scheduler.request();
    scheduler.request();
    await vi.advanceTimersByTimeAsync(15000);
    expect(run).toHaveBeenCalledTimes(1);
    release();
    await vi.advanceTimersByTimeAsync(0);
    expect(run).toHaveBeenCalledTimes(2);
    release();
});

it('defers until safe and consumes the pending request once', () => {
    let ready = false;
    const run = vi.fn(async () => {});
    const scheduler = createScheduler(() => ready, run);
    scheduler.request();
    scheduler.request();
    expect(run).not.toHaveBeenCalled();
    ready = true;
    scheduler.resume();
    scheduler.resume();
    expect(run).toHaveBeenCalledTimes(1);
});
