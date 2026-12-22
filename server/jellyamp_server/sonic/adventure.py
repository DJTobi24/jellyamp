"""Sonic Adventure: a listening path between two tracks.

Linearly interpolates between the two seed embeddings and picks the nearest
unused track for each waypoint, deduplicating artists inside a sliding window
so the path doesn't collapse onto one artist's catalogue.
"""

from jellyamp_server.sonic.index import LibraryIndex
from jellyamp_server.sonic.similarity import Library
from jellyamp_server.store import TrackRecord

ARTIST_DEDUPE_WINDOW = 3
# How much farther from the waypoint (cosine distance) a track by a fresh
# artist may be before a repeated artist is preferred after all.
ARTIST_DEDUPE_SLACK = 0.1
# How far a track may lie behind the previous one, as a share of the way from
# start to end. Between two sounds a waypoint is about equally far from both,
# so without this the path could reach the destination's sound, return to the
# start's and cross over a second time. Not 0: tracks of one sound scatter.
MAX_STEP_BACK = 0.25


def adventure_path(
    start: TrackRecord,
    end: TrackRecord,
    candidates: Library,
    steps: int,
) -> list[tuple[str, int, float]]:
    """Returns (item_id, position, distance-to-waypoint); endpoints included."""
    if steps < 1:
        return [(start.item_id, 0, 0.0), (end.item_id, 1, 0.0)]

    index = LibraryIndex.wrap(candidates)
    used = index.mask([start.item_id, end.item_id])
    # Every track's position along the way: 0 at the start, 1 at the end.
    direction = end.embedding - start.embedding
    length = float(direction @ direction) or 1.0
    progress = (index.matrix @ direction - float(start.embedding @ direction)) / length
    reached = 0.0
    recent_artists: list[str | None] = [start.artist_id]
    path: list[tuple[str, int, float]] = [(start.item_id, 0, 0.0)]

    for step in range(1, steps + 1):
        t = step / (steps + 1)
        waypoint = (1.0 - t) * start.embedding + t * end.embedding
        behind = used | (progress < reached - MAX_STEP_BACK)
        if behind.all():  # nothing left ahead: better a step back than a gap
            behind = used
        blocked = behind.copy()
        for artist in recent_artists[-ARTIST_DEDUPE_WINDOW:]:
            if artist:
                blocked |= index.artist_mask(artist)
        distances = index.distances(waypoint)
        best = index.closest(distances, 1, blocked)
        closest = index.closest(distances, 1, behind)
        # Variety must not derail the journey: in a library with few artists
        # the only "fresh" artist may be sonically far off the path.
        if closest and (not best or best[0][1] > closest[0][1] + ARTIST_DEDUPE_SLACK):
            best = closest
        if not best:
            continue
        track, distance = best[0]
        row = index.row(track.item_id)
        used[row] = True
        reached = float(progress[row])
        recent_artists.append(track.artist_id)
        path.append((track.item_id, step, distance))

    path.append((end.item_id, len(path), 0.0))
    # Re-number positions densely (skipped waypoints must not leave holes).
    return [(item_id, position, distance) for position, (item_id, _, distance) in enumerate(path)]
