import { onActivated, onBeforeUnmount, onDeactivated, onMounted, watch } from 'vue';
import { getCurrentUserInfo, isUserLogined, isUserUnlocked } from '@/lib/userstate.ts';
import { useAccountsStore } from '@/stores/account.ts';
import { useTransactionCategoriesStore } from '@/stores/transactionCategory.ts';
import { useTransactionTagsStore } from '@/stores/transactionTag.ts';
import { useTransactionsStore } from '@/stores/transaction.ts';
import { useOverviewStore } from '@/stores/overview.ts';
import { useStatisticsStore } from '@/stores/statistics.ts';

interface Page {
    mobile?: boolean;
    ready: () => boolean;
    refresh: (valid: () => boolean) => Promise<unknown> | void;
}

export function createScheduler(ready: () => boolean, run: () => Promise<void>) {
    let pending = false;
    let busy = false;
    let next = 0;
    let timer: ReturnType<typeof setTimeout> | undefined;

    function resume(): void {
        if (!pending || busy || timer !== undefined || !ready()) return;
        const delay = next - Date.now();
        if (delay > 0) {
            timer = setTimeout(() => {
                timer = undefined;
                resume();
            }, delay);
            return;
        }
        pending = false;
        busy = true;
        next = Date.now() + 12000;
        run().catch(() => {
            // Retry on the next foreground event, never poll on failure.
        }).finally(() => {
            busy = false;
            resume();
        });
    }

    return {
        resume,
        request() {
            pending = true;
            resume();
        },
        cancel() {
            pending = false;
            clearTimeout(timer);
            timer = undefined;
        }
    };
}

export async function settle(tasks: Promise<unknown>[]): Promise<void> {
    const results = await Promise.allSettled(tasks);
    if (results.some(result => result.status === 'rejected')) throw new Error('Refresh failed');
}

async function refreshStores(): Promise<void> {
    const accounts = useAccountsStore();
    const categories = useTransactionCategoriesStore();
    const tags = useTransactionTagsStore();
    const transactions = useTransactionsStore();
    accounts.updateAccountListInvalidState(true);
    categories.updateTransactionCategoryListInvalidState(true);
    tags.updateTransactionTagListInvalidState(true); // loadAllTags also fetches groups
    useOverviewStore().updateTransactionOverviewInvalidState(true);
    transactions.updateTransactionListInvalidState(true);
    transactions.updateTransactionReconciliationStatementInvalidState(true);
    useStatisticsStore().updateTransactionStatisticsInvalidState(true);
    await settle([
        accounts.loadAllAccounts({ force: false }),
        categories.loadAllCategories({ force: false }),
        tags.loadAllTags({ force: false })
    ]);
}

let active: Page | undefined;
let generation = 0;
let installed = false;
let user: string | undefined;

function safe(): boolean {
    const focus = document.activeElement;
    return document.visibilityState === 'visible' && navigator.onLine && isUserLogined() &&
        isUserUnlocked() && !!user && getCurrentUserInfo()?.username === user &&
        !!active?.ready() && !focus?.matches('input, textarea, select') &&
        !(focus instanceof HTMLElement && focus.isContentEditable) &&
        !document.querySelector('.modal-in, .modal-out, .dialog-backdrop-in, .popup-backdrop-in, .actions-backdrop-in, .sheet-backdrop-in, .popover-backdrop-in, .v-overlay--active, .dragging-item, .sortable-chosen, .ptr-pull-down, .ptr-pull-up, .ptr-refreshing, .page-current .sortable-enabled, .batch-selection, [aria-multiselectable="true"] [aria-selected="true"]');
}

const scheduler = createScheduler(safe, async () => {
    const page = active;
    const id = generation;
    const valid = () => generation === id && active === page && safe();
    await refreshStores();
    try {
        if (valid()) await page?.refresh(valid);
    } finally {
        if (!valid() && user && isUserLogined() && user === getCurrentUserInfo()?.username) scheduler.request();
    }
});

function resume(): void {
    const current = isUserLogined() ? getCurrentUserInfo()?.username : undefined;
    if (current !== user) {
        generation++;
        scheduler.cancel();
        user = current;
    }
    scheduler.resume();
}

function install(): void {
    if (installed) return;
    installed = true;
    let away = document.hidden;
    function leave(): void {
        away = true;
        generation++;
    }
    function enter(): void {
        if (document.hidden) return;
        resume();
        if (away) {
            away = false;
            scheduler.request();
        }
    }
    window.addEventListener('blur', leave);
    window.addEventListener('pagehide', leave);
    window.addEventListener('offline', leave);
    window.addEventListener('focus', enter);
    window.addEventListener('pageshow', event => {
        if (event.persisted) away = true;
        enter();
    });
    document.addEventListener('visibilitychange', () => document.hidden ? leave() : enter());
    window.addEventListener('online', enter);
    window.addEventListener('storage', resume);
    document.addEventListener('focusout', () => queueMicrotask(resume));
    window.addEventListener('scroll', scheduler.resume, true);
    new MutationObserver(() => scheduler.resume()).observe(document.body, {
        subtree: true, childList: true, attributes: true, attributeFilter: ['class', 'aria-selected']
    });
}

export function useForegroundRefresh(page: Page) {
    function activate(): void {
        if (active !== page) {
            generation++;
            active = page;
        }
        queueMicrotask(resume);
    }
    function deactivate(): void {
        if (active === page) {
            generation++;
            active = undefined;
        }
    }
    onMounted(install);
    if (!page.mobile) {
        onMounted(activate);
        onActivated(activate);
        onDeactivated(deactivate);
    }
    onBeforeUnmount(deactivate);
    watch(page.ready, ready => {
        if (active !== page) return;
        if (!ready) generation++;
        else resume();
    }, { flush: 'post' });
    return { activate, deactivate };
}
