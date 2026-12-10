#include <stdint.h>

typedef int32_t Status;
typedef uint32_t ThreadID;
typedef uint16_t Link;

extern Status NtWaitForAlertByThreadId(const void *address, const int64_t *timeout);
extern Status NtAlertThreadByThreadId(void *id);
extern Status RtlVirtualUnwind2(uint32_t type, uint64_t base, uint64_t pc, const void *entry,
                                unsigned char *context, unsigned char *in_function,
                                void **handler_data, uint64_t *frame_ret, void *context_pointers,
                                uint64_t *low_limit, uint64_t *high_limit, void **language_handler,
                                uint32_t flags);

void *cell_virtual_unwind(uint32_t type, uint64_t base, uint64_t pc, const void *entry,
                          unsigned char *context, void **handler_data, uint64_t *frame_ret,
                          void *context_pointers) {
    void *dummy_handler_data = 0;
    uint64_t dummy_frame = 0;
    void *language_handler = 0;
    if (!handler_data) handler_data = &dummy_handler_data;
    if (!frame_ret) frame_ret = &dummy_frame;
    if (RtlVirtualUnwind2(type, base, pc, entry, context, 0, handler_data, frame_ret,
                          context_pointers, 0, 0, &language_handler, 0)) {
        *(uint64_t *)(context + 0xf8) = 0;
        return 0;
    }
    return language_handler;
}

#define QUEUE_COUNT 256
#define WAITER_COUNT 256
#define ALERTED 0x101
#define TIMED_OUT 0x102
#define INVALID_PARAMETER ((Status)0xc000000d)
#define NO_MEMORY ((Status)0xc0000017)

struct Waiter {
    const volatile void *address;
    uint64_t generation;
    ThreadID thread;
    Link next;
};

struct Queue {
    int lock;
    Link head;
    Link tail;
    Link free;
    uint64_t generation;
    struct Waiter waiters[WAITER_COUNT + 1];
};

static struct Queue queues[QUEUE_COUNT];

static struct Queue *queue_for(const volatile void *address) {
    return &queues[((uintptr_t)address >> 4) & (QUEUE_COUNT - 1)];
}

static void lock_queue(struct Queue *queue) {
    while (__atomic_exchange_n(&queue->lock, 1, __ATOMIC_ACQUIRE))
        __builtin_ia32_pause();
}

static void unlock_queue(struct Queue *queue) {
    __atomic_store_n(&queue->lock, 0, __ATOMIC_RELEASE);
}

static void init_queue(struct Queue *queue) {
    for (Link i = 1; i < WAITER_COUNT; ++i) queue->waiters[i].next = i + 1;
    queue->free = 1;
}

static void unlink_waiter(struct Queue *queue, Link current, Link previous) {
    struct Waiter *waiter = &queue->waiters[current];
    if (previous) queue->waiters[previous].next = waiter->next;
    else queue->head = waiter->next;
    if (queue->tail == current) queue->tail = previous;
    waiter->address = 0;
    waiter->next = queue->free;
    queue->free = current;
}

static int address_matches(const volatile void *address, const void *compare, uint64_t size) {
    switch (size) {
        case 1: return *(const volatile uint8_t *)address == *(const uint8_t *)compare;
        case 2: return *(const volatile uint16_t *)address == *(const uint16_t *)compare;
        case 4: return *(const volatile uint32_t *)address == *(const uint32_t *)compare;
        case 8: return *(const volatile uint64_t *)address == *(const uint64_t *)compare;
        default: return 0;
    }
}

Status cell_wait(const volatile void *address, const void *compare, uint64_t size, const int64_t *timeout) {
    if (size != 1 && size != 2 && size != 4 && size != 8) return INVALID_PARAMETER;
    const unsigned char *teb;
    __asm__("movq %%gs:0x30, %0" : "=r"(teb));
    ThreadID thread = *(const ThreadID *)(teb + 0x48);
    struct Queue *queue = queue_for(address);
    lock_queue(queue);
    if (!address_matches(address, compare, size)) {
        unlock_queue(queue);
        return 0;
    }
    if (!queue->generation) init_queue(queue);
    Link index = queue->free;
    if (!index) {
        unlock_queue(queue);
        return NO_MEMORY;
    }

    struct Waiter *waiter = &queue->waiters[index];
    queue->free = waiter->next;
    uint64_t generation = ++queue->generation;
    waiter->address = address;
    waiter->thread = thread;
    waiter->generation = generation;
    waiter->next = 0;
    if (queue->tail) queue->waiters[queue->tail].next = index;
    else queue->head = index;
    queue->tail = index;
    unlock_queue(queue);

    Status result = NtWaitForAlertByThreadId(0, timeout);
    lock_queue(queue);
    if (waiter->address && waiter->generation == generation) {
        Link previous = 0;
        for (Link item = queue->head; item && item != index; item = queue->waiters[item].next)
            previous = item;
        unlink_waiter(queue, index, previous);
    } else if (result == TIMED_OUT) {
        // A wake already removed this entry and sent its alert while holding the lock.
        const int64_t poll = 0;
        NtWaitForAlertByThreadId(0, &poll);
    }
    unlock_queue(queue);
    return result == ALERTED ? 0 : result;
}

static void wake(const volatile void *address, int all) {
    if (!address) return;
    struct Queue *queue = queue_for(address);
    lock_queue(queue);
    Link previous = 0;
    Link index = queue->head;
    while (index) {
        struct Waiter *waiter = &queue->waiters[index];
        Link next = waiter->next;
        if (waiter->address == address) {
            ThreadID thread = waiter->thread;
            unlink_waiter(queue, index, previous);
            Status result = NtAlertThreadByThreadId((void *)(uintptr_t)thread);
            if (!all && result >= 0) break;
        } else {
            previous = index;
        }
        index = next;
    }
    unlock_queue(queue);
}

void cell_wake_all(const volatile void *address) { wake(address, 1); }
void cell_wake_one(const volatile void *address) { wake(address, 0); }
