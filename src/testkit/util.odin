// Re-exports of shared zero-dependency test utilities from `stury:testkit/util`.
package testkit

import "stury:testkit/util"

Failing :: util.Failing
failing_allocator :: util.failing_allocator
unknown_allocator :: util.unknown_allocator
Sweep :: util.Sweep
sweep_failures :: util.sweep_failures
Poisoning :: util.Poisoning
POISON :: util.POISON
poisoning_allocator :: util.poisoning_allocator

SEED :: util.SEED
ROUNDS :: util.ROUNDS
TIMEOUT_SECONDS :: util.TIMEOUT_SECONDS
deadline :: util.deadline
sampled :: util.sampled
rounds :: util.rounds
seeded :: util.seeded

thread_instructions :: util.thread_instructions

Counting_Arena :: util.Counting_Arena
counting_arena_init :: util.counting_arena_init
counting_arena_destroy :: util.counting_arena_destroy
counting_arena_allocator :: util.counting_arena_allocator
map_guarded :: util.map_guarded
unmap_guarded :: util.unmap_guarded
