package.path = "./?.lua;reading_order/?.lua;" .. package.path
local Geometry = require("xy_cut")

local cases = {
    {
        name = "1. Standard 2x3 grid",
        mode = "manga",
        panels = {
            { id=1, x=410, y=20,  w=370, h=350 },
            { id=2, x=20,  y=20,  w=370, h=350 },
            { id=3, x=410, y=390, w=370, h=350 },
            { id=4, x=20,  y=390, w=370, h=350 },
            { id=5, x=410, y=760, w=370, h=350 },
            { id=6, x=20,  y=760, w=370, h=350 },
        },
    },
    {
        name = "2. Tall RIGHT + 2 stacked LEFT (jittered x!)",
        mode = "manga",
        panels = {
            { id=1, x=420, y=20,  w=360, h=740 },
            { id=2, x=20,  y=20,  w=375, h=360 },
            { id=3, x=28,  y=400, w=372, h=360 }, -- shifted 8px right of #2!
        },
    },
    {
        name = "3. Tall LEFT + 2 stacked RIGHT (jittered x!)",
        mode = "manga",
        panels = {
            { id=1, x=418, y=20,  w=360, h=360 },
            { id=2, x=426, y=400, w=354, h=360 },
            { id=3, x=20,  y=20,  w=380, h=740 },
        },
    },
    {
        name = "4. Banner + (Tall Left | 2 Stacked Right) + Bottom Banner",
        mode = "manga",
        panels = {
            { id=1, x=20,  y=20,  w=760, h=250 },
            { id=2, x=410, y=290, w=370, h=280 },
            { id=3, x=415, y=590, w=365, h=280 },
            { id=4, x=20,  y=290, w=370, h=580 },
            { id=5, x=20,  y=890, w=760, h=280 },
        },
    },
    {
        name = "5. Slanted YOLO rows (12% vertical overlap between row 1 & 2)",
        mode = "manga",
        panels = {
            { id=1, x=410, y=20,  w=370, h=380 },
            { id=2, x=20,  y=20,  w=370, h=420 },
            { id=3, x=410, y=405, w=370, h=360 },
            { id=4, x=20,  y=450, w=370, h=340 },
        },
    },
    {
        name = "6. Slanted YOLO rows (10% overlap across full 3-row page)",
        mode = "manga",
        panels = {
            { id=1, x=410, y=20,  w=370, h=350 },
            { id=2, x=20,  y=30,  w=370, h=360 },
            { id=3, x=420, y=365, w=360, h=350 },
            { id=4, x=20,  y=375, w=370, h=350 },
            { id=5, x=430, y=710, w=350, h=350 },
            { id=6, x=20,  y=715, w=370, h=350 },
        },
    },
    {
        name = "7. Double-page spread (Right page 1-3, then Left page 4-6)",
        mode = "manga",
        panels = {
            { id=1, x=830,  y=20,  w=750, h=350 },
            { id=2, x=1220, y=390, w=360, h=360 },
            { id=3, x=830,  y=390, w=370, h=360 },
            { id=4, x=410,  y=20,  w=370, h=350 },
            { id=5, x=20,   y=20,  w=370, h=350 },
            { id=6, x=20,   y=390, w=760, h=360 },
        },
    },
    {
        name = "8. Double-page spread WITH full-width top panoramic banner",
        mode = "manga",
        panels = {
            { id=1, x=20,   y=20,  w=1560, h=320 },
            { id=2, x=830,  y=360, w=750,  h=360 },
            { id=3, x=830,  y=740, w=750,  h=380 },
            { id=4, x=20,   y=360, w=760,  h=360 },
            { id=5, x=20,   y=740, w=760,  h=380 },
        },
    },
    {
        name = "9. 3-column vertical strips (side-by-side RTL)",
        mode = "manga",
        panels = {
            { id=1, x=540, y=30, w=240, h=1000 },
            { id=2, x=280, y=20, w=240, h=1000 },
            { id=3, x=20,  y=40, w=240, h=1000 },
        },
    },
    {
        name = "10. 3-stacked RIGHT beside 2-stacked LEFT (overlapping middles)",
        mode = "manga",
        panels = {
            { id=1, x=410, y=20,  w=370, h=340 },
            { id=2, x=415, y=380, w=365, h=340 },
            { id=3, x=420, y=740, w=360, h=340 },
            { id=4, x=20,  y=20,  w=370, h=520 },
            { id=5, x=25,  y=560, w=365, h=520 },
        },
    },
    {
        name = "11. 4-panel pinwheel (no clean H or V cut!)",
        mode = "manga",
        panels = {
            { id=1, x=300, y=20,  w=480, h=360 },
            { id=2, x=520, y=400, w=260, h=680 },
            { id=3, x=20,  y=20,  w=260, h=680 },
            { id=4, x=20,  y=720, w=480, h=360 },
        },
    },
    {
        name = "12. Inset reaction panel inside bottom-left of big splash",
        mode = "manga",
        panels = {
            { id=1, x=20,  y=20,  w=760, h=1100 },
            { id=2, x=50,  y=750, w=260, h=300 },
        },
    },
    {
        name = "13. Diagonal slash row (25% overlap in BOTH X and Y)",
        mode = "manga",
        panels = {
            { id=1, x=350, y=20,  w=430, h=420 },
            { id=2, x=20,  y=100, w=440, h=420 },
            { id=3, x=20,  y=540, w=760, h=500 },
        },
    },
    {
        name = "14. Wide right + narrow left (same row, right slightly lower)",
        mode = "manga",
        panels = {
            { id=1, x=300, y=40,  w=480, h=350 },
            { id=2, x=20,  y=20,  w=260, h=370 },
            { id=3, x=20,  y=410, w=760, h=350 },
        },
    },
    {
        name = "15. Spread with slight 3% spine gutter bleed",
        mode = "manga",
        panels = {
            { id=1, x=790, y=20,  w=790, h=500 }, -- bleeds slightly left of 800
            { id=2, x=795, y=540, w=785, h=500 },
            { id=3, x=20,  y=20,  w=790, h=500 }, -- bleeds slightly right of 800
            { id=4, x=20,  y=540, w=785, h=500 },
        },
    },
    {
        name = "16. Staircase diagonal 3-step (top-right -> mid -> bot-left)",
        mode = "manga",
        panels = {
            { id=1, x=480, y=20,  w=300, h=360 },
            { id=2, x=250, y=180, w=300, h=360 },
            { id=3, x=20,  y=340, w=300, h=360 },
        },
    },
    {
        name = "17. Single narrow tall right column + 2x2 grid on left",
        mode = "manga",
        panels = {
            { id=1, x=560, y=20,  w=220, h=960 },
            { id=2, x=300, y=20,  w=240, h=470 },
            { id=3, x=20,  y=20,  w=260, h=470 },
            { id=4, x=300, y=510, w=240, h=470 },
            { id=5, x=20,  y=510, w=260, h=470 },
        },
    },
    {
        name = "18. Comic LTR mode (Tall Right | 2 Stacked Left -> 1,2,3)",
        mode = "comic",
        panels = {
            { id=1, x=20,  y=20,  w=370, h=360 },
            { id=2, x=25,  y=400, w=365, h=360 },
            { id=3, x=410, y=20,  w=370, h=740 },
        },
    },
}

    -- Extra cases 19 & 20
    table.insert(cases, {
        name = "19. 2x2 grid on RIGHT + single tall LEFT column (mirror of #17)",
        mode = "manga",
        panels = {
            { id=1, x=540, y=20,  w=240, h=470 },
            { id=2, x=280, y=20,  w=240, h=470 },
            { id=3, x=540, y=510, w=240, h=470 },
            { id=4, x=280, y=510, w=240, h=470 },
            { id=5, x=20,  y=20,  w=240, h=960 },
        },
    })
    table.insert(cases, {
        name = "20. Complex 7-panel shonen page (banner + 3-col + 2-row + footer)",
        mode = "manga",
        panels = {
            { id=1, x=20,  y=20,  w=760, h=200 },
            { id=2, x=540, y=240, w=240, h=460 },
            { id=3, x=280, y=240, w=240, h=220 },
            { id=4, x=20,  y=240, w=240, h=220 },
            { id=5, x=280, y=480, w=240, h=220 },
            { id=6, x=20,  y=480, w=240, h=220 },
            { id=7, x=20,  y=720, w=760, h=260 },
        },
    })
    table.insert(cases, {
        name = "21. Portrait page: tall top banner + wide 2x2 bottom grid (Dandadan p.15)",
        mode = "manga",
        panels = {
            { id=1, x=20,  y=20,  w=760, h=580 }, -- huge top banner
            { id=2, x=380, y=620, w=400, h=260 }, -- row 2 right
            { id=3, x=20,  y=620, w=340, h=260 }, -- row 2 left
            { id=4, x=380, y=900, w=400, h=260 }, -- row 3 right
            { id=5, x=20,  y=900, w=340, h=260 }, -- row 3 left
        },
    })
    table.insert(cases, {
        name = "22. Top-right corner inset inside wrap-around panel (Dandadan p.44)",
        mode = "manga",
        panels = {
            { id=1, x=420, y=24,  w=356, h=260 }, -- top-right corner box
            { id=2, x=20,  y=20,  w=760, h=580 }, -- wrap-around L-shaped main panel
            { id=3, x=20,  y=620, w=760, h=300 },
        },
    })
local passed = 0
for _, c in ipairs(cases) do
    local input = {}
    for i = #c.panels, 1, -1 do
        table.insert(input, c.panels[i])
    end
    Geometry.sortReadingOrder(input, c.mode)
    local got = {}
    local ok = true
    for i, p in ipairs(input) do
        table.insert(got, tostring(p.id))
        if p.id ~= i then ok = false end
    end
    if ok then passed = passed + 1 end
    print(string.format("[%s] %-62s got=[%s]", ok and "PASS" or "FAIL", c.name, table.concat(got, ",")))
end
print(string.format("\nTOTAL: %d / %d passed", passed, #cases))
