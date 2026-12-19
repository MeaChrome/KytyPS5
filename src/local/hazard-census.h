#pragma once

// KYTY_HAZARD_CENSUS=1 (default off; one relaxed load per call when off): a counter-only census of the guest's full
// barriers (CommandProcessor::EmitGlobalBarrier). It changes no command and records nothing for the GPU.
//
// Question: how many of the barriers that are really recorded order anything? A barrier at the end of window k orders
// the accesses of window k (between the barrier before it and this one) ahead of the accesses of window k+1. It is
// "free" (the census sees no need for it) when no access of window k+1 overlaps a write of window k (read after write,
// write after write) and no write of window k+1 overlaps a read of window k (write after read). Ranges are guest
// addresses: buffers (BufferCache::ObtainBuffer, with the written flag) and images (Image::GetBarriers: the image's
// guest range, written by its destination access) share one space, so a buffer and an image over the same memory
// overlap (the cautious side).
//
// Counted as NEEDED whenever the census cannot tell: pointer reads and writes (BDA, NoteUnknown), recorded work no
// access note covers, a window with more ranges than it keeps. Not seen at all (and so counted free if nothing else
// overlaps): anything the notes above do not reach (the emulator's own clears, copies by direct vk calls, the super
// resolution passes). The result is an upper bound of the free barriers, and the "work without notes" test below is
// what keeps it honest. Read the access counters next to it (HzAccessBuffer/Image).
//
// Threads: one thread records the guest's barriers; accesses from another thread (the weave's workers) are counted
// (HzAccessForeign) and not noted, so run the census with the weave off (the barrier count does not change with it).

#include "live-counters.h"

#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <thread>
#include <vector>

namespace HazardCensus {

enum Kind : uint8_t { Cs, Gfx, Cache, Release };

inline std::atomic_bool g_on {[] {
	const char* value = std::getenv("KYTY_HAZARD_CENSUS");
	return value != nullptr && value[0] == '1';
}()};

[[nodiscard]] inline bool On() { return g_on.load(std::memory_order_relaxed); }

struct Range {
	uint64_t begin, end;
};

struct Window {
	std::vector<Range> writes, reads;
	uint64_t           accesses = 0;
	uint64_t           work     = 0; // the recorded work count when the window began
	bool               unknown  = false;
	bool               overflow = false;
	void               Clear(uint64_t at_work) {
		writes.clear();
		reads.clear();
		accesses = 0;
		work     = at_work;
		unknown  = false;
		overflow = false;
	}
};

struct State {
	std::thread::id owner {};
	Window          current, before; // `before`: the window the open barrier ended
	bool            open = false;    // a barrier waits for its first hazard
	Kind            kind = Cs;
	Kind            next = Cs; // the kind the next barrier is
};
inline State g_state;

constexpr size_t MaxRanges = 4096;

inline bool Overlaps(const std::vector<Range>& ranges, uint64_t begin, uint64_t end) {
	for (const auto& range: ranges)
		if (range.begin < end && begin < range.end) return true;
	return false;
}

// The barrier waiting on its first hazard turned out needed, for `reason`.
inline void Needed(LiveCounters::Id reason) {
	g_state.open = false;
	LiveCounters::Add(reason);
}

// The barrier had no hazard from the window it ended to the next barrier.
inline void Free() {
	g_state.open = false;
	constexpr LiveCounters::Id ids[] = {LiveCounters::HzFreeCs, LiveCounters::HzFreeGfx, LiveCounters::HzFreeCache,
	                                    LiveCounters::HzFreeRelease};
	LiveCounters::Add(ids[g_state.kind]);
}

// The callers' event type, set right before EmitGlobalBarrier.
inline void SetKind(Kind kind) {
	if (On()) g_state.next = kind;
}

// A full barrier is recorded now (the guest thread, after the copy-run and dedupe skips). `work`: the recorded work count.
inline void Barrier(uint64_t work) {
	if (!On()) return;
	auto& s = g_state;
	if (s.owner == std::thread::id {}) s.owner = std::this_thread::get_id();
	if (s.owner != std::this_thread::get_id()) return;
	if (s.open) {
		// (The window since the open barrier: work recorded with no note of an access is counted as needed.)
		if (s.current.accesses == 0 && work != s.current.work)
			Needed(LiveCounters::HzNeedUnknownWork);
		else {
			if (s.current.accesses == 0) LiveCounters::Add(LiveCounters::HzFreeEmpty);
			Free();
		}
	}
	constexpr LiveCounters::Id ids[] = {LiveCounters::HzBarriersCs, LiveCounters::HzBarriersGfx,
	                                    LiveCounters::HzBarriersCache, LiveCounters::HzBarriersRelease};
	LiveCounters::Add(ids[s.next]);
	std::swap(s.before, s.current);
	s.current.Clear(work + 1); // (this barrier's own recorded call)
	s.kind = s.next;
	s.open = true;
	// What the window before could not show: pointers.
	if (s.before.unknown) Needed(LiveCounters::HzNeedUnknownBda);
	else if (s.before.overflow) Needed(LiveCounters::HzNeedOverflow);
}

// An access of `size` bytes at guest address `address`, written or read, by buffer (false) or image (true).
inline void Access(uint64_t address, uint64_t size, bool write, bool image) {
	if (!On()) return;
	auto& s = g_state;
	if (s.owner == std::thread::id {}) return; // (before the first barrier)
	if (s.owner != std::this_thread::get_id()) {
		LiveCounters::Add(LiveCounters::HzAccessForeign);
		return;
	}
	if (size == 0) return;
	LiveCounters::Add(image ? LiveCounters::HzAccessImage : LiveCounters::HzAccessBuffer);
	const uint64_t begin = address, end = address + size;
	auto&          w     = s.current;
	++w.accesses;
	if (s.open) {
		if (write) {
			if (Overlaps(s.before.writes, begin, end)) Needed(LiveCounters::HzNeedWaw);
			else if (Overlaps(s.before.reads, begin, end)) Needed(LiveCounters::HzNeedWar);
		} else if (Overlaps(s.before.writes, begin, end)) {
			Needed(LiveCounters::HzNeedRaw);
		}
	}
	auto& ranges = write ? w.writes : w.reads;
	if (ranges.size() >= MaxRanges) {
		w.overflow = true;
		if (s.open) Needed(LiveCounters::HzNeedOverflow);
		return;
	}
	if (!ranges.empty() && ranges.back().begin == begin && ranges.back().end == end) return; // (a repeat)
	ranges.push_back({begin, end});
}

// An access through pointers (BDA) or any other the census cannot place: the open barrier is kept, and so is the next
// one (the window's own writes are unknown).
inline void NoteUnknown() {
	if (!On()) return;
	auto& s = g_state;
	if (s.owner == std::thread::id {}) return;
	if (s.owner != std::this_thread::get_id()) {
		LiveCounters::Add(LiveCounters::HzAccessForeign);
		return;
	}
	s.current.unknown = true;
	++s.current.accesses;
	if (s.open) Needed(LiveCounters::HzNeedUnknownBda);
}

} // namespace HazardCensus
