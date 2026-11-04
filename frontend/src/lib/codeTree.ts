/** Tree helpers for cost codes (Task 7.2). */

type Node = { id: string; parent_id: string | null };

/** The hidden set after ticking `id` back on in "Choose codes".
 *
 *  Hiding a code hides everything under it, so when `id` sits under a hidden
 *  code, that hidden ancestor is shown again and every child off the path from
 *  it down to `id` is hidden instead: only the ticked branch comes back. */
export function showBranch(codes: Node[], hidden: Set<string>, id: string): Set<string> {
  const parentOf = new Map(codes.map((c) => [c.id, c.parent_id]));
  const path: string[] = [];   // id, its parent, ..., the root
  for (let at: string | null | undefined = id; at; at = parentOf.get(at)) path.push(at);
  const next = new Set(hidden);
  const top = path.reduce((found, node, index) => (index > 0 && hidden.has(node) ? index : found), -1);
  if (top > 0) {
    const onPath = new Set(path);
    for (const node of path.slice(1, top + 1)) {
      for (const c of codes) if (c.parent_id === node && !onPath.has(c.id)) next.add(c.id);
      next.delete(node);
    }
  }
  next.delete(id);
  return next;
}
