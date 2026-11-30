-- Run from the repository root with LuaJIT. No MoonLoader/game process required.
local file = assert(io.open('StateHelper BETA.lua', 'rb'))
local source = file:read('*a')
file:close()
assert(loadstring(source))

suui = {ulower = function(s) return s:lower() end}
tkui = {pc = setmetatable({}, {__mode = 'k'}), values = {}}
smartTicketState = {selected = {}}
for _, name in ipairs({
    'suui.parse_pen', 'suui.article_tip', 'tkui.digits', 'tkui.presets', 'tkui.parse_pen',
    'tkui.pen_of', 'tkui.amount_from_input', 'tkui.valid_amount', 'tkui.find_sel', 'tkui.recalc',
    'tkui.set_sel', 'tkui.remove_sel', 'tkui.reset'
}) do
    local first = assert(source:find('function ' .. name .. '(', 1, true))
    local last = assert(source:find('\nend', first, true)) + 3
    assert(loadstring(source:sub(first, last)))()
end

local range = tkui.parse_pen('2500000-5000000', '')
assert(range.kind == 'range' and range.min == 2500000 and range.max == 5000000)
assert(tkui.valid_amount(range, 2500000))
assert(tkui.valid_amount(range, 3750000))
assert(tkui.valid_amount(range, 5000000))
for _, value in ipairs({2499999, 5000001, 0, -1, 2.5, math.huge}) do
    assert(not tkui.valid_amount(range, value))
end
assert(not tkui.valid_amount(range, 0 / 0))

local reverse = tkui.parse_pen('5000000-2500000', '')
assert(reverse.min == 2500000 and reverse.max == 5000000)
assert(tkui.parse_pen('3000000-3000000', '').kind == 'fixed')
local legacy = tkui.parse_pen('5000000|25000000', '')
assert(legacy.kind == 'choice')
assert(tkui.valid_amount(legacy, 25000000))
assert(not tkui.valid_amount(legacy, 10000000))
local upto = tkui.parse_pen('\208\180\208\190 500000', '')
assert(upto.kind == 'upto' and tkui.valid_amount(upto, 123456))
assert(upto.min == 1)
assert(tkui.valid_amount(upto, 1))
assert(not tkui.valid_amount(upto, 0))

local parking = {penalty = '5000000-10000000', range = {5000000, 10000000}}
assert(tkui.pen_of(parking).min == 5000000)
assert(tkui.valid_amount(tkui.pen_of(parking), 7500000))
local repeated = {penalty = '500000', repeatBase = 500000}
local repeat_pen = tkui.pen_of(repeated)
assert(repeat_pen.repeated and repeat_pen.kind == 'choice')
assert(tkui.valid_amount(repeat_pen, 500000))
assert(tkui.valid_amount(repeat_pen, 1000000))
assert(not tkui.valid_amount(repeat_pen, 750000))

local custom = {penalty = 'custom', customAmount = true}
local custom_pen = tkui.pen_of(custom)
assert(custom_pen.kind == 'custom')
assert(tkui.valid_amount(custom_pen, 1234567))
assert(not tkui.valid_amount(custom_pen, 2147483648))
local bribe_pen = tkui.pen_of({penalty = 'custom', customAmount = true, amountMultiplier = 3})
assert(tkui.amount_from_input(bribe_pen, 1000000) == 3000000)
assert(tkui.valid_amount(bribe_pen, 3000000))
assert(not tkui.valid_amount(bribe_pen, 1000000))
local double_bribe = tkui.pen_of({penalty = 'custom', customAmount = true, amountMultiplier = 2})
assert(tkui.amount_from_input(double_bribe, 1000000) == 2000000)
assert(tkui.valid_amount(double_bribe, 2000000))
assert(not tkui.valid_amount(double_bribe, 2000001))
local minimum_pen = tkui.pen_of({penalty = 'custom', customAmount = true, minAmount = 10000})
assert(not tkui.valid_amount(minimum_pen, 9999))
assert(tkui.valid_amount(minimum_pen, 10000))
local parking_pen = tkui.pen_of({penalty = 'custom', customAmount = true, amountLabel = 'Fine'})
assert(tkui.amount_from_input(parking_pen, 123456) == 123456)
tkui.set_sel('test', custom, 1234567)
assert(smartTicketState.totalMoney == 1234567)
tkui.set_sel('test', custom, 0)
assert(smartTicketState.totalMoney == 1234567)
tkui.remove_sel('test')
assert(smartTicketState.totalMoney == 0)
tkui.values.stale = 1
tkui.reset()
assert(tkui.values.stale == nil)
local low, high = suui.parse_pen('reference')
assert(low == 0 and high == 0)
low, high = suui.parse_pen('1-5')
assert(low == 1 and high == 5)
low, high = suui.parse_pen('1-6')
assert(low == 1 and high == 6)
local tip = suui.article_tip({text = 'Text - description', details = 'SA-MP 1-6', note = 'One \226\128\148 two \226\128\147 three'})
assert(not tip:find(' - ', 1, true))
assert(not tip:find('\226\128\148', 1, true))
assert(not tip:find('\226\128\147', 1, true))
assert(tip:find('SA-MP 1-6', 1, true))
print('Police penalty regression checks passed')
