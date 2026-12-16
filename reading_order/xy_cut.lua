--- Geometry helpers used by panel collection and panel-position matching.
---
--- @class PPGeometryModule
local Geometry = {}

--- Build a stable integer key for a rectangle.
---
--- @param rect PPRect Rectangle-like table.
--- @return string key Colon-delimited floored coordinates.
function Geometry.rectKey(rect)
    return table.concat({
        math.floor(rect.x or 0),
        math.floor(rect.y or 0),
        math.floor(rect.w or 0),
        math.floor(rect.h or 0),
    }, ":")
end

--- Return a rectangle's center point.
---
--- @param rect PPRect Rectangle-like table.
--- @return number x Center x coordinate.
--- @return number y Center y coordinate.
function Geometry.rectCenter(rect)
    return (rect.x or 0) + (rect.w or 0) / 2, (rect.y or 0) + (rect.h or 0) / 2
end

--- Return the smallest rectangle containing both `a` and `b`.
---
--- @param a PPRect First rectangle.
--- @param b PPRect Second rectangle.
--- @return PPRect union Bounding box of both rectangles.
function Geometry.rectUnion(a, b)
    local x = math.min(a.x or 0, b.x or 0)
    local y = math.min(a.y or 0, b.y or 0)
    local right = math.max((a.x or 0) + (a.w or 0), (b.x or 0) + (b.w or 0))
    local bottom = math.max((a.y or 0) + (a.h or 0), (b.y or 0) + (b.h or 0))
    return { x = x, y = y, w = right - x, h = bottom - y }
end

--- Test whether a point is inside a rectangle, including the edges.
---
--- @param rect PPRect Rectangle-like table.
--- @param pos PPPagePosition|{x:number,y:number} Point-like table.
--- @return boolean contains Whether the point lies inside the rectangle.
function Geometry.rectContains(rect, pos)
    return pos.x >= rect.x and pos.x <= rect.x + rect.w
        and pos.y >= rect.y and pos.y <= rect.y + rect.h
end

--- Return whether two rectangles are close enough vertically to count as a row.
---
--- @param a PPRect First rectangle.
--- @param b PPRect Second rectangle.
--- @return boolean same_row Whether rectangle centers belong to the same row.
function Geometry.sameRow(a, b)
    local ay = (a.y or 0) + (a.h or 0) / 2
    local by = (b.y or 0) + (b.h or 0) / 2
    return math.abs(ay - by) <= math.max(a.h or 0, b.h or 0) * 0.45
end

--- Sort panels into reading order for a reading mode.
---
--- Uses a Recursive X-Y Cut (BSP) layout tree designed specifically for manga:
---   1. Double-page spread spine detection: on landscape spreads, if a clean
---      vertical cut exists near the center spine, finish the right page first
---      (manga RTL) or left page first (comic LTR). If a panoramic banner spans
---      the spine, horizontal cut naturally isolates the banner first, and the
---      remaining spread splits cleanly on the next recursion!
---   2. Horizontal-first cuts with progressive soft overlap tolerance (0%, 8%,
---      16% trim per edge) so slanted/tilted YOLO boxes that overlap vertically
---      by 5-15% stay grouped in their true rows instead of collapsing the page.
---   3. Vertical cuts (RTL for manga, LTR for comic) handle tall panels beside
---      stacked panels, uneven multi-column stacks (e.g. 3-vs-2), and vertical
---      strips accurately even when X coordinates are slightly jittered.
---   4. Irreducible cluster fallback:
---        a) Containment/inset peel (backdrop splash panel before nested inset)
---        b) Topological top-right peel (handles pinwheels & deep diagonal
---           slashes), recursing back into X-Y Cut on the remaining panels!
---
--- @param panels PPPanel[] Unordered panel rectangles.
--- @param mode PPReadingMode Reading order mode ("manga" or "comic").
--- @return PPPanel[] panels The same table, sorted in place.
function Geometry.sortReadingOrder(panels, mode)
    if #panels <= 1 then
        return panels
    end

    local is_comic = (mode == "comic")

    -- Always sort using the un-expanded structural panel frame (rx, ry, rw, rh)
    -- when provided by panel_daemon, so speech-bubble display padding never
    -- disturbs reading-order geometry!
    local function sx(p) return p.rx or p.x or 0 end
    local function sy(p) return p.ry or p.y or 0 end
    local function sw(p) return p.rw or p.w or 0 end
    local function sh(p) return p.rh or p.h or 0 end

    local function groupBounds(grp)
        local min_x, min_y = math.huge, math.huge
        local max_x, max_y = -math.huge, -math.huge
        for _, p in ipairs(grp) do
            local x1 = sx(p)
            local y1 = sy(p)
            local x2 = x1 + sw(p)
            local y2 = y1 + sh(p)
            if x1 < min_x then min_x = x1 end
            if y1 < min_y then min_y = y1 end
            if x2 > max_x then max_x = x2 end
            if y2 > max_y then max_y = y2 end
        end
        return min_x, min_y, max_x, max_y
    end

    --- Find a horizontal cut separating `grp` into top (A) and bottom (B) using
    --- soft-trimmed vertical intervals (`tol` fraction trimmed from top & bottom).
    local function findHorizontalCut(grp, tol)
        local items = {}
        for i, p in ipairs(grp) do
            local y = sy(p)
            local h = math.max(1, sh(p))
            local pad = h * tol
            items[i] = { p = p, a = y + pad, b = y + h - pad }
        end
        table.sort(items, function(u, v)
            if u.a ~= v.a then return u.a < v.a end
            return u.b < v.b
        end)

        local best_idx, best_gap = nil, -math.huge
        local max_b = items[1].b
        for i = 1, #items - 1 do
            if items[i].b > max_b then
                max_b = items[i].b
            end
            local gap = items[i + 1].a - max_b
            if gap >= 0 and gap > best_gap then
                best_gap = gap
                best_idx = i
            end
        end
        if not best_idx then
            return nil, nil
        end
        local top_grp, bot_grp = {}, {}
        for i = 1, best_idx do top_grp[i] = items[i].p end
        for i = best_idx + 1, #items do bot_grp[i - best_idx] = items[i].p end
        return top_grp, bot_grp
    end

    --- Find a vertical cut separating `grp` into left (L) and right (R).
    --- If `center_only` is true, only accepts cuts near the horizontal center
    --- (35%..65% of group width) for double-page spread spine splitting.
    local function findVerticalCut(grp, tol, center_only)
        local min_x, _, max_x, _ = groupBounds(grp)
        local span_w = math.max(1, max_x - min_x)

        local items = {}
        for i, p in ipairs(grp) do
            local x = sx(p)
            local w = math.max(1, sw(p))
            local pad = w * tol
            items[i] = { p = p, a = x + pad, b = x + w - pad }
        end
        table.sort(items, function(u, v)
            if u.a ~= v.a then return u.a < v.a end
            return u.b < v.b
        end)

        local best_idx, best_unlock, best_score = nil, -1, -math.huge
        local max_b = items[1].b
        for i = 1, #items - 1 do
            if items[i].b > max_b then
                max_b = items[i].b
            end
            local gap = items[i + 1].a - max_b
            if gap >= 0 then
                local cut_x = (max_b + items[i + 1].a) * 0.5
                local rel = (cut_x - min_x) / span_w
                if not center_only or (rel >= 0.35 and rel <= 0.65) then
                    local unlock = 0
                    if not center_only then
                        -- 1-step lookahead: prefer vertical cuts that cleanly isolate
                        -- tall blocker panels and unlock horizontal row cuts on the rest!
                        local lg, rg = {}, {}
                        for k = 1, i do lg[k] = items[k].p end
                        for k = i + 1, #items do rg[k - i] = items[k].p end
                        if #lg == 1 or findHorizontalCut(lg, 0.08) ~= nil then unlock = unlock + 1 end
                        if #rg == 1 or findHorizontalCut(rg, 0.08) ~= nil then unlock = unlock + 1 end
                    end
                    local score = center_only and (-math.abs(rel - 0.5)) or gap
                    if unlock > best_unlock or (unlock == best_unlock and score > best_score) then
                        best_unlock = unlock
                        best_score = score
                        best_idx = i
                    end
                end
            end
        end
        if not best_idx then
            return nil, nil
        end
        local left_grp, right_grp = {}, {}
        for i = 1, best_idx do left_grp[i] = items[i].p end
        for i = best_idx + 1, #items do right_grp[i - best_idx] = items[i].p end
        return left_grp, right_grp
    end

    --- Detect a backdrop/container panel that encloses >= 75% of another panel.
    --- If the enclosed panel sits right at the reading entrance corner (top-right
    --- in manga RTL, top-left in comic LTR), read that corner inset FIRST (e.g.
    --- L-shaped manga wrap-around panels); otherwise read the backdrop FIRST.
    local function findContainerPanel(grp)
        local best_idx, best_area = nil, -1
        for i, a in ipairs(grp) do
            local ax1, ay1 = sx(a), sy(a)
            local aw, ah = math.max(1, sw(a)), math.max(1, sh(a))
            local ax2, ay2 = ax1 + aw, ay1 + ah
            local area_a = aw * ah
            for j, b in ipairs(grp) do
                if i ~= j then
                    local bx1, by1 = sx(b), sy(b)
                    local bw, bh = math.max(1, sw(b)), math.max(1, sh(b))
                    local bx2, by2 = bx1 + bw, by1 + bh
                    local area_b = bw * bh
                    if area_a > area_b * 1.8 then
                        local iw = math.max(0, math.min(ax2, bx2) - math.max(ax1, bx1))
                        local ih = math.max(0, math.min(ay2, by2) - math.max(ay1, by1))
                        if (iw * ih) / area_b >= 0.75 then
                            local at_entrance
                            if is_comic then
                                at_entrance = (by1 <= ay1 + ah * 0.10) and (bx1 <= ax1 + aw * 0.10)
                            else
                                at_entrance = (by1 <= ay1 + ah * 0.10) and (bx2 >= ax2 - aw * 0.10)
                            end
                            if at_entrance then
                                return j
                            elseif area_a > best_area then
                                best_area = area_a
                                best_idx = i
                            end
                        end
                    end
                end
            end
        end
        return best_idx
    end

    --- Pick the single "first to read" panel from an irreducible cluster (e.g.
    --- 4-panel pinwheel or deeply overlapping diagonal slash) via topological
    --- blocker count + top-right (manga) / top-left (comic) entrance score.
    local function pickNextIrreducible(grp)
        local min_x, min_y, max_x, max_y = groupBounds(grp)
        local span_w = math.max(1, max_x - min_x)
        local span_h = math.max(1, max_y - min_y)

        local best_i = 1
        local best_blockers = math.huge
        local best_score = math.huge

        for i, p in ipairs(grp) do
            local px1, py1 = sx(p), sy(p)
            local pw, ph = math.max(1, sw(p)), math.max(1, sh(p))
            local px2, py2 = px1 + pw, py1 + ph

            local blockers = 0
            for j, q in ipairs(grp) do
                if i ~= j then
                    local qx1, qy1 = sx(q), sy(q)
                    local qw, qh = math.max(1, sw(q)), math.max(1, sh(q))
                    local qx2, qy2 = qx1 + qw, qy1 + qh

                    local x_ov = math.min(px2, qx2) - math.max(px1, qx1)
                    local y_ov = math.min(py2, qy2) - math.max(py1, qy1)

                    -- q is strictly above p (with horizontal overlap)
                    local above = (qy2 <= py1 + math.min(ph, qh) * 0.15)
                        and (x_ov > math.min(pw, qw) * 0.10)
                    -- q is strictly ahead horizontally (with vertical overlap)
                    local ahead_h
                    if is_comic then
                        ahead_h = (qx2 <= px1 + math.min(pw, qw) * 0.15)
                            and (y_ov > math.min(ph, qh) * 0.15)
                    else
                        ahead_h = (qx1 >= px2 - math.min(pw, qw) * 0.15)
                            and (y_ov > math.min(ph, qh) * 0.15)
                    end
                    if above or ahead_h then
                        blockers = blockers + 1
                    end
                end
            end

            -- Entrance-corner distance (smaller = read earlier)
            local dy = (py1 - min_y) / span_h
            local dx = is_comic and ((px1 - min_x) / span_w) or ((max_x - px2) / span_w)
            local score = dy * 1.35 + dx

            if blockers < best_blockers or (blockers == best_blockers and score < best_score) then
                best_blockers = blockers
                best_score = score
                best_i = i
            end
        end

        return best_i
    end

    local TOLERANCES = { 0.0, 0.08, 0.16 }
    local page_min_x, page_min_y, page_max_x, page_max_y = groupBounds(panels)
    local page_span_w = math.max(1, page_max_x - page_min_x)
    local page_span_h = math.max(1, page_max_y - page_min_y)
    local is_page_spread = (page_span_w > page_span_h * 1.15)

    local function sortGroup(grp, out)
        local n = #grp
        if n == 0 then
            return
        elseif n == 1 then
            table.insert(out, grp[1])
            return
        end

        -- 1. Double-page spread spine split: ONLY when the ENTIRE PAGE is a
        --    landscape spread AND this sub-group spans across both pages!
        --    (Never triggers on wide bottom halves of normal portrait pages.)
        if is_page_spread then
            local min_x, _, max_x, _ = groupBounds(grp)
            if (max_x - min_x) >= page_span_w * 0.80 then
                local left_g, right_g = findVerticalCut(grp, 0.06, true)
                if left_g and right_g then
                    if is_comic then
                        sortGroup(left_g, out)
                        sortGroup(right_g, out)
                    else
                        sortGroup(right_g, out)
                        sortGroup(left_g, out)
                    end
                    return
                end
            end
        end

        -- 2. Horizontal-first cuts (progressive soft overlap tolerance)
        for _, tol in ipairs(TOLERANCES) do
            local top_g, bot_g = findHorizontalCut(grp, tol)
            if top_g and bot_g then
                sortGroup(top_g, out)
                sortGroup(bot_g, out)
                return
            end
        end

        -- 3. Vertical cuts (RTL for manga, LTR for comic)
        for _, tol in ipairs(TOLERANCES) do
            local left_g, right_g = findVerticalCut(grp, tol, false)
            if left_g and right_g then
                if is_comic then
                    sortGroup(left_g, out)
                    sortGroup(right_g, out)
                else
                    sortGroup(right_g, out)
                    sortGroup(left_g, out)
                end
                return
            end
        end

        -- 4a. Containment / inset peel (backdrop panel comes before nested inset)
        local container_i = findContainerPanel(grp)
        local peel_i = container_i or pickNextIrreducible(grp)

        -- Emit peeled panel and recurse back into X-Y Cut on the rest!
        table.insert(out, grp[peel_i])
        local rest = {}
        for i, p in ipairs(grp) do
            if i ~= peel_i then
                table.insert(rest, p)
            end
        end
        sortGroup(rest, out)
    end

    local ordered = {}
    sortGroup(panels, ordered)

    for i, p in ipairs(ordered) do
        panels[i] = p
    end
    return panels
end

return Geometry
