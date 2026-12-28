--[[
	RoChess Bot
	Version 1.1.1

	Plays RoChess! games for you (bot games and online/rated games).
	Any live game session is played - there is no bot-only filter.

	How to use:
	  1. Execute this script while in RoChess! (any executor with require support).
	  2. Start any game (against a bot or online).
	  3. The window shows the position; Auto Play moves for you automatically.

	Move sources (Settings -> Engine):
	  Auto      : game's VortexBot/Bot engine first, built-in alpha-beta fallback
	  Built-in  : self-contained 0x88 alpha-beta engine in this script
	  Game only : only the game's own engine modules

	API: _G.RoChessBot (getState, getReport, setAuto, think, setEngine,
	     setThink, setDelay, setShowArrow, copyFen, copyReport, unload)
]]

-- 1. Services, compatibility helpers, settings and shared state

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local LocalPlayer = Players.LocalPlayer

local VERSION = "1.1.1"
local BOT_ONLY = false

-- forward declarations shared between sections
local UI
local buildReport

-- optional executor capabilities
local function hasClipboard()
	return type(setclipboard) == "function"
end

local function executorName()
	if type(identifyexecutor) == "function" then
		local ok, name, ver = pcall(identifyexecutor)
		if ok and name then
			return tostring(name) .. (ver and (" " .. tostring(ver)) or "")
		end
	end
	return "unknown"
end

-- ---------------------------------------------------------------------------
-- tunables + user settings
-- ---------------------------------------------------------------------------
local EngineChoices = {
	{ id = "auto", label = "Auto: Vortex, then built-in" },
	{ id = "builtin", label = "Built-in engine only" },
	{ id = "game", label = "Game engine only" },
}
local ThinkChoices = { 0.4, 0.8, 1.5, 2.5, 4.0 }
local DelayChoices = { 0.15, 0.4, 0.8, 1.5 }

local Settings = {
	autoPlay = true,
	engineIndex = 1,
	thinkIndex = 3, -- 1.5 s
	delayIndex = 2, -- 0.4 s
	showArrow = true,
}

local State = {
	unloaded = false,
	uiReady = false,
	loading = true,
	nextLoadAt = 0,

	sessionRef = nil,
	gameToken = nil,
	gameCount = 0,

	positionKey = nil,
	best = nil,
	bestAt = 0,
	thinking = false,
	lastAttemptKey = nil,
	retryAt = 0,
	forcePlay = false,
	nextThinkAt = 0,
	movesPlayed = 0,
	playedThisGame = 0,
	errorCount = 0,

	arrowKey = nil,
	arrowUci = nil,

	status = "Starting...",
	detail = "Loading...",
	tone = "info",
	infoGame = "Game: waiting for a game",
	infoEngine = "Engine: --",
	infoBest = "Best: --",
	infoStats = "Played: 0 moves | Games seen: 0",

	activity = {},
	debugDepth = nil,
}

-- ---------------------------------------------------------------------------
-- small helpers
-- ---------------------------------------------------------------------------
local function now()
	return os.clock()
end

local function log(msg)
	local line = "[RoChessBot] " .. tostring(msg)
	print(line)
end

local function addActivity(line)
	local stamp = string.format("%.1f", now())
	State.activity[#State.activity + 1] = stamp .. "s " .. tostring(line)
	while #State.activity > 40 do
		table.remove(State.activity, 1)
	end
end

local function clamp(v, lo, hi)
	if v < lo then return lo end
	if v > hi then return hi end
	return v
end

local function cloneList(list)
	local out = {}
	if type(list) == "table" then
		for i = 1, #list do
			out[i] = list[i]
		end
	end
	return out
end

local function trim(s)
	return (string.gsub(tostring(s or ""), "^%s*(.-)%s*$", "%1"))
end

-- Session classification is defined once, up front, so tick, UI, report and
-- snapshot always call the same non-nil helper.
local function classifySession(s)
	if type(s) ~= "table" then
		return "none"
	end
	local kind = s.kind
	if kind == "bot" then
		return "bot"
	elseif kind == "online" then
		return "online"
	end
	return "other"
end

local function setStatus(tone, main, detail)
	State.tone = tone or "info"
	State.status = main or ""
	State.detail = detail or ""
end

local function formatScore(cp)
	if type(cp) ~= "number" then
		return ""
	end
	local a = math.abs(cp)
	local MATE = 30000
	if a > MATE - 1000 then
		local plies = MATE - a
		local moves = math.max(1, math.ceil(plies / 2))
		return string.format("mate in %d (%sM%d)", moves, cp > 0 and "+" or "-", moves)
	end
	return string.format("%s%.2f", cp >= 0 and "+" or "-", a / 100)
end

local function describeBest(best)
	if not best then
		return "--"
	end
	local parts = { best.source or "engine" }
	if best.source == "Built-in" then
		if best.depth then parts[#parts + 1] = "depth " .. tostring(best.depth) end
		if best.score then parts[#parts + 1] = "eval " .. formatScore(best.score) end
		if best.nodes then parts[#parts + 1] = tostring(best.nodes) .. " nodes" end
	elseif best.depth then
		parts[#parts + 1] = "depth " .. tostring(best.depth)
	end
	return table.concat(parts, " | ")
end

local function describeBestShort(best)
	if not best then
		return "--"
	end
	local parts = { best.source or "engine" }
	if best.depth then
		parts[#parts + 1] = "d" .. tostring(best.depth)
	end
	if best.score then
		parts[#parts + 1] = formatScore(best.score)
	end
	if best.nodes then
		parts[#parts + 1] = tostring(best.nodes) .. " nodes"
	end
	return table.concat(parts, ", ")
end

-- 2. Built-in chess engine: board, FEN, make/unmake, attack detection
-- Self-contained 0x88 engine (no Roblox APIs) used as the fallback move finder
-- when the game's own engine modules are unavailable. Also powers hints/analysis.

local Engine = {}

do
	local EMPTY, PAWN, KNIGHT, BISHOP, ROOK, QUEEN, KING = 0, 1, 2, 3, 4, 5, 6
	local MATE = 30000
	local INF = 40000

	Engine.MATE = MATE
	Engine.PAWN, Engine.KNIGHT, Engine.BISHOP, Engine.ROOK, Engine.QUEEN, Engine.KING = PAWN, KNIGHT, BISHOP, ROOK, QUEEN, KING

	local pieceChars = {
		[1] = "P", [2] = "N", [3] = "B", [4] = "R", [5] = "Q", [6] = "K",
		[-1] = "p", [-2] = "n", [-3] = "b", [-4] = "r", [-5] = "q", [-6] = "k",
	}
	local charPieces = {}
	for k, v in pairs(pieceChars) do
		charPieces[v] = k
	end

	local FILES = "abcdefgh"
	local KNIGHT_OFFS = { 33, 31, 18, 14, -14, -18, -31, -33 }
	local KING_OFFS = { 16, -16, 1, -1, 17, 15, -15, -17 }
	local BISHOP_DIRS = { 17, 15, -15, -17 }
	local ROOK_DIRS = { 16, -16, 1, -1 }

	local function onBoard(sq)
		return sq >= 0 and sq < 128 and (sq % 16) < 8
	end

	local function sqToAlg(sq)
		local f = sq % 16
		return string.sub(FILES, f + 1, f + 1) .. tostring(math.floor(sq / 16) + 1)
	end

	local function algToSq(alg)
		if type(alg) ~= "string" or #alg < 2 then
			return nil
		end
		local f = string.byte(alg, 1) - 96
		local r = tonumber(string.sub(alg, 2, 2))
		if not r or f < 1 or f > 8 or r < 1 or r > 8 then
			return nil
		end
		return (r - 1) * 16 + (f - 1)
	end

	local function algToIndex64(alg)
		if type(alg) ~= "string" or #alg < 2 then
			return nil
		end
		local f = string.byte(alg, 1) - 97
		local r = tonumber(string.sub(alg, 2, 2))
		if not r or f < 0 or f > 7 or r < 1 or r > 8 then
			return nil
		end
		return (r - 1) * 8 + f
	end

	local function index64ToAlg(i)
		i = math.floor(tonumber(i) or -1)
		if i < 0 or i > 63 then
			return nil
		end
		local f = i % 8
		return string.sub(FILES, f + 1, f + 1) .. tostring(math.floor(i / 8) + 1)
	end

	Engine.algToSq = algToSq
	Engine.sqToAlg = sqToAlg
	Engine.algToIndex64 = algToIndex64
	Engine.index64ToAlg = index64ToAlg

	-- Move encoding: from + to * 128 + promo * 16384 (promo is a piece type: 2..5, 0 = none)
	local function encodeMove(from, to, promo)
		return from + to * 128 + (promo or 0) * 16384
	end

	local function moveFrom(m)
		return m % 128
	end

	local function moveTo(m)
		return math.floor(m / 128) % 128
	end

	local function movePromo(m)
		return math.floor(m / 16384)
	end

	local UCI_PROMO = { [KNIGHT] = "n", [BISHOP] = "b", [ROOK] = "r", [QUEEN] = "q" }
	local PROMO_CHAR = { n = KNIGHT, b = BISHOP, r = ROOK, q = QUEEN }

	local function moveToUci(m)
		local s = sqToAlg(moveFrom(m)) .. sqToAlg(moveTo(m))
		local p = UCI_PROMO[movePromo(m)]
		if p then
			s ..= p
		end
		return s
	end

	Engine.encodeMove = encodeMove
	Engine.moveFrom = moveFrom
	Engine.moveTo = moveTo
	Engine.movePromo = movePromo
	Engine.moveToUci = moveToUci

	-- -------------------------------------------------------------------------
	-- Zobrist hashing: two 26-bit halves combined into one exact 52-bit number
	-- -------------------------------------------------------------------------
	local function makeRng(seed)
		local s = seed % 2147483647
		if s <= 0 then
			s += 1
		end
		return function()
			s = (s * 48271) % 2147483647
			return s
		end
	end
	local rng = makeRng(20261227)
	local function rnd26()
		return rng() % 67108864
	end
	local ZLO, ZHI = {}, {}
	for pi = 0, 12 do
		ZLO[pi] = {}
		ZHI[pi] = {}
		for sq = 0, 127 do
			ZLO[pi][sq] = rnd26()
			ZHI[pi][sq] = rnd26()
		end
	end
	local CZLO, CZHI, EZLO, EZHI = {}, {}, {}, {}
	for i = 1, 16 do
		CZLO[i] = rnd26()
		CZHI[i] = rnd26()
	end
	for i = 1, 8 do
		EZLO[i] = rnd26()
		EZHI[i] = rnd26()
	end
	local SLO, SHI = rnd26(), rnd26()
	local bxor = bit32.bxor

	local function hashKey(pos)
		return pos.hlo * 67108864 + pos.hhi
	end
	Engine.hashKey = hashKey

	local function computeHash(pos)
		local lo, hi = 0, 0
		for sq = 0, 127 do
			local p = pos.board[sq]
			if p ~= 0 then
				lo = bxor(lo, ZLO[p + 6][sq])
				hi = bxor(hi, ZHI[p + 6][sq])
			end
		end
		lo = bxor(lo, CZLO[pos.castling + 1])
		hi = bxor(hi, CZHI[pos.castling + 1])
		if pos.ep >= 0 then
			local f = pos.ep % 16 + 1
			lo = bxor(lo, EZLO[f])
			hi = bxor(hi, EZHI[f])
		end
		if pos.side < 0 then
			lo = bxor(lo, SLO)
			hi = bxor(hi, SHI)
		end
		pos.hlo, pos.hhi = lo, hi
	end

	-- -------------------------------------------------------------------------
	-- Position creation / FEN
	-- -------------------------------------------------------------------------
	local function emptyPos()
		local b = {}
		for i = 0, 127 do
			b[i] = 0
		end
		return {
			board = b,
			side = 1,
			castling = 0,
			ep = -1,
			half = 0,
			full = 1,
			wk = -1,
			bk = -1,
			hlo = 0,
			hhi = 0,
			ply = 0,
			stack = {},
		}
	end

	local START_FEN = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"
	Engine.START_FEN = START_FEN

	function Engine.parseFen(fen)
		if type(fen) ~= "string" then
			return nil, "fen must be a string"
		end
		local f1, f2, f3, f4, f5, f6 = string.match(fen, "^%s*(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s*(%S*)%s*(%S*)")
		if not f1 then
			return nil, "fen needs at least 4 fields"
		end
		local pos = emptyPos()
		local rank, file = 7, 0
		for i = 1, #f1 do
			local ch = string.sub(f1, i, i)
			if ch == "/" then
				if file ~= 8 or rank < 0 then
					return nil, "bad fen rank width"
				end
				rank -= 1
				file = 0
			else
				local n = tonumber(ch)
				if n then
					file += n
				else
					local p = charPieces[ch]
					if not p then
						return nil, "bad piece char: " .. ch
					end
					if file > 7 or rank < 0 then
						return nil, "bad fen square"
					end
					pos.board[rank * 16 + file] = p
					file += 1
				end
			end
		end
		if rank ~= 0 or file ~= 8 then
			return nil, "bad fen board"
		end
		if f2 == "w" then
			pos.side = 1
		elseif f2 == "b" then
			pos.side = -1
		else
			return nil, "bad side to move"
		end
		if f3 ~= "-" then
			for i = 1, #f3 do
				local c = string.sub(f3, i, i)
				if c == "K" then
					pos.castling += 1
				elseif c == "Q" then
					pos.castling += 2
				elseif c == "k" then
					pos.castling += 4
				elseif c == "q" then
					pos.castling += 8
				end
			end
		end
		if f4 ~= "-" then
			local sq = algToSq(f4)
			if not sq then
				return nil, "bad en passant square"
			end
			pos.ep = sq
		end
		pos.half = tonumber(f5) or 0
		pos.full = tonumber(f6) or 1
		for sq = 0, 127 do
			local p = pos.board[sq]
			if p == KING then
				pos.wk = sq
			elseif p == -KING then
				pos.bk = sq
			end
		end
		if pos.wk < 0 or pos.bk < 0 then
			return nil, "missing king"
		end
		computeHash(pos)
		return pos
	end

	function Engine.toFen(pos)
		local out = {}
		for rank = 7, 0, -1 do
			local empty = 0
			local row = {}
			for file = 0, 7 do
				local p = pos.board[rank * 16 + file]
				if p == 0 then
					empty += 1
				else
					if empty > 0 then
						row[#row + 1] = tostring(empty)
						empty = 0
					end
					row[#row + 1] = pieceChars[p]
				end
			end
			if empty > 0 then
				row[#row + 1] = tostring(empty)
			end
			out[#out + 1] = table.concat(row)
		end
		local c = pos.castling
		local castle = ""
		if bit32.band(c, 1) ~= 0 then castle ..= "K" end
		if bit32.band(c, 2) ~= 0 then castle ..= "Q" end
		if bit32.band(c, 4) ~= 0 then castle ..= "k" end
		if bit32.band(c, 8) ~= 0 then castle ..= "q" end
		if castle == "" then castle = "-" end
		local ep = pos.ep >= 0 and sqToAlg(pos.ep) or "-"
		return table.concat(out, "/") .. " " .. (pos.side == 1 and "w" or "b") .. " " .. castle .. " " .. ep .. " " .. tostring(pos.half) .. " " .. tostring(pos.full)
	end

	function Engine.clonePos(pos)
		local b = {}
		for i = 0, 127 do
			b[i] = pos.board[i]
		end
		return {
			board = b,
			side = pos.side,
			castling = pos.castling,
			ep = pos.ep,
			half = pos.half,
			full = pos.full,
			wk = pos.wk,
			bk = pos.bk,
			hlo = pos.hlo,
			hhi = pos.hhi,
			ply = 0,
			stack = {},
		}
	end

	Engine.newPosition = function(fen)
		return Engine.parseFen(fen or START_FEN)
	end

	-- -------------------------------------------------------------------------
	-- Attack detection
	-- -------------------------------------------------------------------------
	local function isAttacked(pos, sq, bySide)
		local b = pos.board
		if bySide == 1 then
			local a = sq - 17
			if onBoard(a) and b[a] == PAWN then return true end
			a = sq - 15
			if onBoard(a) and b[a] == PAWN then return true end
		else
			local a = sq + 17
			if onBoard(a) and b[a] == -PAWN then return true end
			a = sq + 15
			if onBoard(a) and b[a] == -PAWN then return true end
		end
		local nPiece = bySide * KNIGHT
		for i = 1, 8 do
			local t = sq + KNIGHT_OFFS[i]
			if onBoard(t) and b[t] == nPiece then
				return true
			end
		end
		local kPiece = bySide * KING
		for i = 1, 8 do
			local t = sq + KING_OFFS[i]
			if onBoard(t) and b[t] == kPiece then
				return true
			end
		end
		local bq = bySide * BISHOP
		local qq = bySide * QUEEN
		for i = 1, 4 do
			local d = BISHOP_DIRS[i]
			local t = sq + d
			while onBoard(t) do
				local p = b[t]
				if p ~= 0 then
					if p == bq or p == qq then
						return true
					end
					break
				end
				t += d
			end
		end
		local rq = bySide * ROOK
		for i = 1, 4 do
			local d = ROOK_DIRS[i]
			local t = sq + d
			while onBoard(t) do
				local p = b[t]
				if p ~= 0 then
					if p == rq or p == qq then
						return true
					end
					break
				end
				t += d
			end
		end
		return false
	end

	local function inCheck(pos, side)
		local ksq = side == 1 and pos.wk or pos.bk
		return isAttacked(pos, ksq, -side)
	end

	Engine.isAttacked = isAttacked
	Engine.inCheck = inCheck

	-- -------------------------------------------------------------------------
	-- Make / unmake
	-- -------------------------------------------------------------------------
	local CASTLE_MASK = {}
	for i = 0, 127 do
		CASTLE_MASK[i] = 15
	end
	CASTLE_MASK[0] = 13   -- a1 rook moved/captured: clear WQ
	CASTLE_MASK[4] = 12   -- e1 king moved: clear WK + WQ
	CASTLE_MASK[7] = 14   -- h1 rook moved/captured: clear WK
	CASTLE_MASK[112] = 7  -- a8 rook: clear BQ
	CASTLE_MASK[116] = 3  -- e8 king: clear BK + BQ
	CASTLE_MASK[119] = 11 -- h8 rook: clear BK

	local function makeMove(pos, move)
		local from = move % 128
		local to = math.floor(move / 128) % 128
		local promo = math.floor(move / 16384)
		local b = pos.board
		local piece = b[from]
		local side = piece > 0 and 1 or -1
		local absP = piece > 0 and piece or -piece

		local nextPly = pos.ply + 1
		local st = pos.stack[nextPly]
		if not st then
			st = {}
			pos.stack[nextPly] = st
		end
		st.move = move
		st.castling = pos.castling
		st.ep = pos.ep
		st.half = pos.half
		st.full = pos.full
		st.wk = pos.wk
		st.bk = pos.bk
		st.hlo = pos.hlo
		st.hhi = pos.hhi
		st.cap = 0
		st.capSq = -1
		st.rookFrom = -1
		st.rookTo = -1
		pos.ply = nextPly

		local lo, hi = pos.hlo, pos.hhi
		if pos.ep >= 0 then
			local f = pos.ep % 16 + 1
			lo = bxor(lo, EZLO[f])
			hi = bxor(hi, EZHI[f])
		end
		lo = bxor(lo, CZLO[pos.castling + 1])
		hi = bxor(hi, CZHI[pos.castling + 1])
		lo = bxor(lo, SLO)
		hi = bxor(hi, SHI)

		local captured = b[to]

		-- lift the moving piece
		lo = bxor(lo, ZLO[piece + 6][from])
		hi = bxor(hi, ZHI[piece + 6][from])
		b[from] = 0

		-- captures (including en passant)
		if absP == PAWN and to == pos.ep and captured == 0 and (to % 16) ~= (from % 16) then
			local victimSq = to - side * 16
			local victim = b[victimSq]
			st.cap = victim
			st.capSq = victimSq
			if victim ~= 0 then
				lo = bxor(lo, ZLO[victim + 6][victimSq])
				hi = bxor(hi, ZHI[victim + 6][victimSq])
			end
			b[victimSq] = 0
		elseif captured ~= 0 then
			st.cap = captured
			st.capSq = to
			lo = bxor(lo, ZLO[captured + 6][to])
			hi = bxor(hi, ZHI[captured + 6][to])
		end

		-- place the piece (or its promotion)
		local placed = promo > 0 and (side * promo) or piece
		b[to] = placed
		lo = bxor(lo, ZLO[placed + 6][to])
		hi = bxor(hi, ZHI[placed + 6][to])

		-- castling rook jump + king square tracking
		if absP == KING then
			local rf, rt = -1, -1
			if to - from == 2 then
				rf, rt = from + 3, from + 1
			elseif to - from == -2 then
				rf, rt = from - 4, from - 1
			end
			if rf >= 0 then
				local rook = b[rf]
				b[rf] = 0
				b[rt] = rook
				st.rookFrom, st.rookTo = rf, rt
				lo = bxor(lo, ZLO[rook + 6][rf])
				hi = bxor(hi, ZHI[rook + 6][rf])
				lo = bxor(lo, ZLO[rook + 6][rt])
				hi = bxor(hi, ZHI[rook + 6][rt])
			end
			if side == 1 then
				pos.wk = to
			else
				pos.bk = to
			end
		end

		-- castling rights
		pos.castling = bit32.band(pos.castling, CASTLE_MASK[from], CASTLE_MASK[to])
		lo = bxor(lo, CZLO[pos.castling + 1])
		hi = bxor(hi, CZHI[pos.castling + 1])

		-- new en passant square
		pos.ep = -1
		if absP == PAWN and (to - from == 32 or to - from == -32) then
			pos.ep = from + side * 16
			local f = pos.ep % 16 + 1
			lo = bxor(lo, EZLO[f])
			hi = bxor(hi, EZHI[f])
		end

		-- clocks and side
		if absP == PAWN or st.cap ~= 0 then
			pos.half = 0
		else
			pos.half += 1
		end
		if side == -1 then
			pos.full += 1
		end
		pos.hlo, pos.hhi = lo, hi
		pos.side = -side
	end

	local function undoMove(pos, move)
		local st = pos.stack[pos.ply]
		pos.ply -= 1
		local from = move % 128
		local to = math.floor(move / 128) % 128
		local promo = math.floor(move / 16384)
		local b = pos.board
		local placed = b[to]
		local side = placed > 0 and 1 or -1

		-- remove the placed piece, restore the moved piece
		b[to] = 0
		b[from] = promo > 0 and (side * PAWN) or placed
		if st.capSq >= 0 then
			b[st.capSq] = st.cap
		end
		if st.rookFrom >= 0 then
			b[st.rookFrom] = b[st.rookTo]
			b[st.rookTo] = 0
		end
		pos.castling = st.castling
		pos.ep = st.ep
		pos.half = st.half
		pos.full = st.full
		pos.wk = st.wk
		pos.bk = st.bk
		pos.hlo = st.hlo
		pos.hhi = st.hhi
		pos.side = -pos.side
	end

	Engine.makeMove = makeMove
	Engine.undoMove = undoMove

	-- -------------------------------------------------------------------------
	-- Move generation (pseudo-legal; legality is filtered by make/unmake)
	-- -------------------------------------------------------------------------
	local function genMoves(pos, list, capturesOnly)
		local b = pos.board
		local us = pos.side
		local n = 0
		local fwd = 16 * us

		-- castling
		if not capturesOnly and pos.castling ~= 0 then
			local c = pos.castling
			if us == 1 then
				if b[4] == KING and b[7] == ROOK and bit32.band(c, 1) ~= 0 and b[5] == 0 and b[6] == 0
					and not isAttacked(pos, 4, -1) and not isAttacked(pos, 5, -1) and not isAttacked(pos, 6, -1) then
					n += 1
					list[n] = encodeMove(4, 6, 0)
				end
				if b[4] == KING and b[0] == ROOK and bit32.band(c, 2) ~= 0 and b[1] == 0 and b[2] == 0 and b[3] == 0
					and not isAttacked(pos, 4, -1) and not isAttacked(pos, 3, -1) and not isAttacked(pos, 2, -1) then
					n += 1
					list[n] = encodeMove(4, 2, 0)
				end
			else
				if b[116] == -KING and b[119] == -ROOK and bit32.band(c, 4) ~= 0 and b[117] == 0 and b[118] == 0
					and not isAttacked(pos, 116, 1) and not isAttacked(pos, 117, 1) and not isAttacked(pos, 118, 1) then
					n += 1
					list[n] = encodeMove(116, 118, 0)
				end
				if b[116] == -KING and b[112] == -ROOK and bit32.band(c, 8) ~= 0 and b[113] == 0 and b[114] == 0 and b[115] == 0
					and not isAttacked(pos, 116, 1) and not isAttacked(pos, 115, 1) and not isAttacked(pos, 114, 1) then
					n += 1
					list[n] = encodeMove(116, 114, 0)
				end
			end
		end

		for rank = 0, 7 do
			local base = rank * 16
			for file = 0, 7 do
				local sq = base + file
				local p = b[sq]
				if p ~= 0 and ((p > 0) == (us == 1)) then
					local absP = p > 0 and p or -p
					if absP == PAWN then
						local promoRank = us == 1 and 7 or 0
						local startRank = us == 1 and 1 or 6
						local one = sq + fwd
						if onBoard(one) and b[one] == 0 then
							if math.floor(one / 16) == promoRank then
								n += 1; list[n] = encodeMove(sq, one, QUEEN)
								n += 1; list[n] = encodeMove(sq, one, ROOK)
								n += 1; list[n] = encodeMove(sq, one, BISHOP)
								n += 1; list[n] = encodeMove(sq, one, KNIGHT)
							elseif not capturesOnly then
								n += 1
								list[n] = encodeMove(sq, one, 0)
								if rank == startRank then
									local two = sq + fwd * 2
									if b[two] == 0 then
										n += 1
										list[n] = encodeMove(sq, two, 0)
									end
								end
							end
						end
						-- captures (left and right diagonals)
						local t = sq + fwd - 1
						if onBoard(t) then
							local tp = b[t]
							if (tp ~= 0 and tp * us < 0) or (tp == 0 and t == pos.ep) then
								if math.floor(t / 16) == promoRank then
									n += 1; list[n] = encodeMove(sq, t, QUEEN)
									n += 1; list[n] = encodeMove(sq, t, ROOK)
									n += 1; list[n] = encodeMove(sq, t, BISHOP)
									n += 1; list[n] = encodeMove(sq, t, KNIGHT)
								else
									n += 1
									list[n] = encodeMove(sq, t, 0)
								end
							end
						end
						t = sq + fwd + 1
						if onBoard(t) then
							local tp = b[t]
							if (tp ~= 0 and tp * us < 0) or (tp == 0 and t == pos.ep) then
								if math.floor(t / 16) == promoRank then
									n += 1; list[n] = encodeMove(sq, t, QUEEN)
									n += 1; list[n] = encodeMove(sq, t, ROOK)
									n += 1; list[n] = encodeMove(sq, t, BISHOP)
									n += 1; list[n] = encodeMove(sq, t, KNIGHT)
								else
									n += 1
									list[n] = encodeMove(sq, t, 0)
								end
							end
						end
					elseif absP == KNIGHT or absP == KING then
						local offs = absP == KNIGHT and KNIGHT_OFFS or KING_OFFS
						for i = 1, 8 do
							local t = sq + offs[i]
							if onBoard(t) then
								local tp = b[t]
								if tp == 0 then
									if not capturesOnly then
										n += 1
										list[n] = encodeMove(sq, t, 0)
									end
								elseif tp * us < 0 then
									n += 1
									list[n] = encodeMove(sq, t, 0)
								end
							end
						end
					else
						local dirs, nd
						if absP == BISHOP then
							dirs, nd = BISHOP_DIRS, 4
						elseif absP == ROOK then
							dirs, nd = ROOK_DIRS, 4
						else
							dirs, nd = KING_OFFS, 8
						end
						for i = 1, nd do
							local d = dirs[i]
							local t = sq + d
							while onBoard(t) do
								local tp = b[t]
								if tp == 0 then
									if not capturesOnly then
										n += 1
										list[n] = encodeMove(sq, t, 0)
									end
								else
									if tp * us < 0 then
										n += 1
										list[n] = encodeMove(sq, t, 0)
									end
									break
								end
								t += d
							end
						end
					end
				end
			end
		end
		return n
	end

	Engine.genMoves = genMoves

	function Engine.legalMoves(pos)
		local list = {}
		local n = genMoves(pos, list, false)
		local out = {}
		local m = 0
		for i = 1, n do
			local mv = list[i]
			makeMove(pos, mv)
			if not inCheck(pos, -pos.side) then
				m += 1
				out[m] = mv
			end
			undoMove(pos, mv)
		end
		return out
	end

	function Engine.inCheckSide(pos, side)
		return inCheck(pos, side)
	end

	function Engine.isCheck(pos)
		return inCheck(pos, pos.side)
	end

	local function findLegalMove(pos, from, to, promoChar)
		local promo = 0
		if type(promoChar) == "string" and promoChar ~= "" then
			promo = PROMO_CHAR[string.lower(string.sub(promoChar, 1, 1))] or 0
		end
		local list = {}
		local n = genMoves(pos, list, false)
		local chosen = nil
		for i = 1, n do
			local mv = list[i]
			if moveFrom(mv) == from and moveTo(mv) == to then
				local pr = movePromo(mv)
				if promo > 0 then
					if pr == promo then
						chosen = mv
						break
					end
				elseif pr == 0 then
					chosen = mv
					break
				elseif pr == QUEEN and not chosen then
					chosen = mv
				end
			end
		end
		if not chosen then
			return nil
		end
		makeMove(pos, chosen)
		local legal = not inCheck(pos, -pos.side)
		undoMove(pos, chosen)
		if not legal then
			return nil
		end
		return chosen
	end

	Engine.findLegalMove = findLegalMove

	function Engine.uciToMove(pos, uci)
		if type(uci) ~= "string" then
			return nil
		end
		local a, b, c = string.match(uci, "^%s*([a-hA-H][1-8])([a-hA-H][1-8])([qrbnQRBN]?)%s*$")
		if not a then
			return nil
		end
		local from = algToSq(string.lower(a))
		local to = algToSq(string.lower(b))
		if not from or not to then
			return nil
		end
		return findLegalMove(pos, from, to, c)
	end

	-- Applies a move (encoded int). The position is modified; returns the move.
	function Engine.applyMove(pos, move)
		makeMove(pos, move)
		pos.ply = 0
		pos.stack = {}
		return move
	end

	-- Applies a UCI move string, returns the encoded move or nil.
	function Engine.applyUci(pos, uci)
		local mv = Engine.uciToMove(pos, uci)
		if not mv then
			return nil
		end
		makeMove(pos, mv)
		pos.ply = 0
		pos.stack = {}
		return mv
	end

	-- Rebuilds a position from a start FEN plus a list of UCI moves.
	function Engine.fromFenAndUcis(fen, ucis)
		local pos, err = Engine.parseFen(fen)
		if not pos then
			return nil, err
		end
		if type(ucis) == "table" then
			for i = 1, #ucis do
				local u = ucis[i]
				if type(u) == "table" then
					u = u.uci or u[1]
				end
				if type(u) ~= "string" then
					return nil, "bad uci at ply " .. tostring(i)
				end
				local mv = Engine.uciToMove(pos, u)
				if not mv then
					return nil, "illegal uci " .. tostring(u) .. " at ply " .. tostring(i)
				end
				makeMove(pos, mv)
			end
		end
		pos.ply = 0
		pos.stack = {}
		return pos
	end

	-- Perft: counts legal move sequences to a given depth (for tests/diagnostics)
	function Engine.perft(pos, depth)
		if depth <= 0 then
			return 1
		end
		local list = {}
		local n = genMoves(pos, list, false)
		local total = 0
		for i = 1, n do
			local mv = list[i]
			makeMove(pos, mv)
			if not inCheck(pos, -pos.side) then
				total += Engine.perft(pos, depth - 1)
			end
			undoMove(pos, mv)
		end
		return total
	end

	-- -------------------------------------------------------------------------
	-- Evaluation: material + piece-square tables (simplified CPW set) + pawns
	-- -------------------------------------------------------------------------
	local function buildPst(rows)
		local t = {}
		for r = 1, 8 do
			local fileIdx = 0
			for num in string.gmatch(rows[r], "%-?%d+") do
				local sq = (8 - r) * 16 + fileIdx
				t[sq] = tonumber(num)
				fileIdx += 1
			end
		end
		return t
	end

	local PAWN_PST = buildPst({
		"  0,  0,  0,  0,  0,  0,  0,  0",
		" 50, 50, 50, 50, 50, 50, 50, 50",
		" 10, 10, 20, 30, 30, 20, 10, 10",
		"  5,  5, 10, 25, 25, 10,  5,  5",
		"  0,  0,  0, 20, 20,  0,  0,  0",
		"  5, -5,-10,  0,  0,-10, -5,  5",
		"  5, 10, 10,-20,-20, 10, 10,  5",
		"  0,  0,  0,  0,  0,  0,  0,  0",
	})
	local KNIGHT_PST = buildPst({
		"-50,-40,-30,-30,-30,-30,-40,-50",
		"-40,-20,  0,  0,  0,  0,-20,-40",
		"-30,  0, 10, 15, 15, 10,  0,-30",
		"-30,  5, 15, 20, 20, 15,  5,-30",
		"-30,  0, 15, 20, 20, 15,  0,-30",
		"-30,  5, 10, 15, 15, 10,  5,-30",
		"-40,-20,  0,  5,  5,  0,-20,-40",
		"-50,-40,-30,-30,-30,-30,-40,-50",
	})
	local BISHOP_PST = buildPst({
		"-20,-10,-10,-10,-10,-10,-10,-20",
		"-10,  0,  0,  0,  0,  0,  0,-10",
		"-10,  0,  5, 10, 10,  5,  0,-10",
		"-10,  5,  5, 10, 10,  5,  5,-10",
		"-10,  0, 10, 10, 10, 10,  0,-10",
		"-10, 10, 10, 10, 10, 10, 10,-10",
		"-10,  5,  0,  0,  0,  0,  5,-10",
		"-20,-10,-10,-10,-10,-10,-10,-20",
	})
	local ROOK_PST = buildPst({
		"  0,  0,  0,  0,  0,  0,  0,  0",
		"  5, 10, 10, 10, 10, 10, 10,  5",
		" -5,  0,  0,  0,  0,  0,  0, -5",
		" -5,  0,  0,  0,  0,  0,  0, -5",
		" -5,  0,  0,  0,  0,  0,  0, -5",
		" -5,  0,  0,  0,  0,  0,  0, -5",
		" -5,  0,  0,  0,  0,  0,  0, -5",
		"  0,  0,  0,  5,  5,  0,  0,  0",
	})
	local QUEEN_PST = buildPst({
		"-20,-10,-10, -5, -5,-10,-10,-20",
		"-10,  0,  0,  0,  0,  0,  0,-10",
		"-10,  0,  5,  5,  5,  5,  0,-10",
		" -5,  0,  5,  5,  5,  5,  0, -5",
		"  0,  0,  5,  5,  5,  5,  0, -5",
		"-10,  5,  5,  5,  5,  5,  0,-10",
		"-10,  0,  5,  0,  0,  0,  0,-10",
		"-20,-10,-10, -5, -5,-10,-10,-20",
	})
	local KING_MG_PST = buildPst({
		"-30,-40,-40,-50,-50,-40,-40,-30",
		"-30,-40,-40,-50,-50,-40,-40,-30",
		"-30,-40,-40,-50,-50,-40,-40,-30",
		"-30,-40,-40,-50,-50,-40,-40,-30",
		"-20,-30,-30,-40,-40,-30,-30,-20",
		"-10,-20,-20,-20,-20,-20,-20,-10",
		" 20, 20,  0,  0,  0,  0, 20, 20",
		" 20, 30, 10,  0,  0, 10, 30, 20",
	})
	local KING_EG_PST = buildPst({
		"-50,-40,-30,-20,-20,-30,-40,-50",
		"-30,-20,-10,  0,  0,-10,-20,-30",
		"-30,-10, 20, 30, 30, 20,-10,-30",
		"-30,-10, 30, 40, 40, 30,-10,-30",
		"-30,-10, 30, 40, 40, 30,-10,-30",
		"-30,-10, 20, 30, 30, 20,-10,-30",
		"-30,-30,  0,  0,  0,  0,-30,-30",
		"-50,-30,-30,-30,-30,-30,-30,-50",
	})
	local PSQT = {
		[PAWN] = PAWN_PST, [KNIGHT] = KNIGHT_PST, [BISHOP] = BISHOP_PST,
		[ROOK] = ROOK_PST, [QUEEN] = QUEEN_PST,
	}
	local VAL = { [0] = 0, [PAWN] = 100, [KNIGHT] = 320, [BISHOP] = 330, [ROOK] = 500, [QUEEN] = 900, [KING] = 0 }
	Engine.VALUES = VAL

	local function mirrorSq(sq)
		return (7 - math.floor(sq / 16)) * 16 + (sq % 16)
	end

	local function evalWhite(pos)
		local b = pos.board
		local score = 0
		local npMaterial = 0
		local wBishops, bBishops = 0, 0
		local wPawnFiles = { 0, 0, 0, 0, 0, 0, 0, 0 }
		local bPawnFiles = { 0, 0, 0, 0, 0, 0, 0, 0 }
		for sq = 0, 127 do
			if sq % 16 < 8 then
				local p = b[sq]
				if p ~= 0 then
					local absP = p > 0 and p or -p
					if p > 0 then
						score += VAL[absP]
						if absP ~= KING then
							score += PSQT[absP][sq]
						end
						if absP >= KNIGHT and absP <= QUEEN then
							npMaterial += VAL[absP]
						end
						if absP == BISHOP then
							wBishops += 1
						elseif absP == PAWN then
							wPawnFiles[sq % 16 + 1] += 1
						end
					else
						score -= VAL[absP]
						if absP ~= KING then
							score -= PSQT[absP][mirrorSq(sq)]
						end
						if absP >= KNIGHT and absP <= QUEEN then
							npMaterial += VAL[absP]
						end
						if absP == BISHOP then
							bBishops += 1
						elseif absP == PAWN then
							bPawnFiles[sq % 16 + 1] += 1
						end
					end
				end
			end
		end
		local endgame = npMaterial <= 2600
		local ktab = endgame and KING_EG_PST or KING_MG_PST
		score += ktab[pos.wk]
		score -= ktab[mirrorSq(pos.bk)]
		if wBishops >= 2 then score += 30 end
		if bBishops >= 2 then score -= 30 end
		for f = 1, 8 do
			local wc = wPawnFiles[f]
			if wc > 1 then score -= 12 * (wc - 1) end
			if wc > 0 then
				local l = f > 1 and wPawnFiles[f - 1] or 0
				local r = f < 8 and wPawnFiles[f + 1] or 0
				if l == 0 and r == 0 then score -= 14 * wc end
			end
			local bc = bPawnFiles[f]
			if bc > 1 then score += 12 * (bc - 1) end
			if bc > 0 then
				local l = f > 1 and bPawnFiles[f - 1] or 0
				local r = f < 8 and bPawnFiles[f + 1] or 0
				if l == 0 and r == 0 then score += 14 * bc end
			end
		end
		return score
	end

	function Engine.evaluate(fenOrPos)
		local pos = fenOrPos
		if type(fenOrPos) == "string" then
			pos = Engine.parseFen(fenOrPos)
		end
		if not pos then return nil end
		return evalWhite(pos)
	end

	-- -------------------------------------------------------------------------
	-- Search: iterative deepening, PVS, quiescence, transposition table
	-- -------------------------------------------------------------------------
	local TIME_ERR = {}
	local TT_SIZE = 32768
	local ttKey, ttDepth, ttFlag, ttScore, ttMoveArr
	local killer1, killer2, history, moveLists, scoreLists, path
	local searchNodes = 0
	local searchDeadline = 0
	local EMPTY_HISTORY = {}

	local function getSlot(pool, ply)
		local l = pool[ply]
		if not l then
			l = {}
			pool[ply] = l
		end
		return l
	end

	local function scoreOf(pos, mv, ttMove, ply, k1, k2, hist)
		if mv == ttMove then
			return 10000000
		end
		local from = mv % 128
		local to = math.floor(mv / 128) % 128
		local promo = math.floor(mv / 16384)
		local b = pos.board
		local victim = b[to]
		local attacker = b[from]
		local absA = attacker > 0 and attacker or -attacker
		if victim == 0 and absA == PAWN and pos.ep >= 0 and to == pos.ep and (to % 16) ~= (from % 16) then
			victim = pos.side == 1 and -PAWN or PAWN
		end
		if victim ~= 0 then
			local absV = victim > 0 and victim or -victim
			local s = 1000000 + VAL[absV] * 16 - VAL[absA]
			if promo > 0 then
				s += VAL[promo]
			end
			return s
		end
		if promo > 0 then
			return 900000 + VAL[promo]
		end
		if mv == k1 then return 800000 end
		if mv == k2 then return 790000 end
		local h = hist[from * 128 + to]
		if h then
			return h > 700000 and 700000 or h
		end
		return 0
	end

	local function quiesce(pos, alpha, beta, ply, qleft, pathArr, pathLen)
		searchNodes += 1
		if searchNodes % 1024 == 0 and os.clock() >= searchDeadline then
			error(TIME_ERR, 0)
		end
		if pos.half >= 100 then
			return 0
		end
		local chk = inCheck(pos, pos.side)
		if chk and qleft <= 0 then
			return evalWhite(pos) * pos.side
		end
		local best = -INF
		if not chk then
			best = evalWhite(pos) * pos.side
			if best >= beta then
				return best
			end
			if best > alpha then
				alpha = best
			end
		end
		local moves = getSlot(moveLists, ply)
		local scores = getSlot(scoreLists, ply)
		local n = genMoves(pos, moves, not chk)
		for i = 1, n do
			scores[i] = scoreOf(pos, moves[i], 0, ply, 0, 0, EMPTY_HISTORY)
		end
		local legal = 0
		for i = 1, n do
			local bi, bs = i, scores[i]
			for j = i + 1, n do
				if scores[j] > bs then
					bs = scores[j]
					bi = j
				end
			end
			if bi ~= i then
				moves[i], moves[bi] = moves[bi], moves[i]
				scores[i], scores[bi] = scores[bi], scores[i]
			end
			local mv = moves[i]
			makeMove(pos, mv)
			if inCheck(pos, -pos.side) then
				undoMove(pos, mv)
			else
				legal += 1
				local sc = -quiesce(pos, -beta, -alpha, ply + 1, qleft - 1, pathArr, pathLen)
				undoMove(pos, mv)
				if sc > best then
					best = sc
					if sc > alpha then
						alpha = sc
						if alpha >= beta then
							break
						end
					end
				end
			end
		end
		if chk and legal == 0 then
			return -MATE + ply
		end
		return best
	end

	local function negamax(pos, depth, alpha, beta, ply, pathArr, pathLen)
		searchNodes += 1
		if searchNodes % 1024 == 0 and os.clock() >= searchDeadline then
			error(TIME_ERR, 0)
		end
		if pos.half >= 100 then
			return 0
		end
		local key = hashKey(pos)
		if ply > 0 and pos.half >= 4 then
			local reps = 0
			for i = pathLen - 2, 1, -2 do
				if pathArr[i] == key then
					reps += 1
					if reps >= 2 then
						return 0
					end
				end
			end
		end
		local chk = inCheck(pos, pos.side)
		if chk and ply < 44 then
			depth += 1
		end
		if depth <= 0 then
			return quiesce(pos, alpha, beta, ply, 8, pathArr, pathLen)
		end

		local idx = key % TT_SIZE + 1
		local ttMove = 0
		if ttKey[idx] == key then
			ttMove = ttMoveArr[idx] or 0
			if ttDepth[idx] >= depth then
				local s = ttScore[idx]
				if s > MATE - 1000 then
					s -= ply
				elseif s < -MATE + 1000 then
					s += ply
				end
				local fl = ttFlag[idx]
				if fl == 0 then
					return s
				elseif fl == 1 and s >= beta then
					return s
				elseif fl == 2 and s <= alpha then
					return s
				end
			end
		end

		local moves = getSlot(moveLists, ply)
		local scores = getSlot(scoreLists, ply)
		local n = genMoves(pos, moves, false)
		for i = 1, n do
			scores[i] = scoreOf(pos, moves[i], ttMove, ply, killer1[ply], killer2[ply], history)
		end

		local origAlpha = alpha
		local bestMove = 0
		local bestScore = -INF
		local legal = 0
		for i = 1, n do
			local bi, bs = i, scores[i]
			for j = i + 1, n do
				if scores[j] > bs then
					bs = scores[j]
					bi = j
				end
			end
			if bi ~= i then
				moves[i], moves[bi] = moves[bi], moves[i]
				scores[i], scores[bi] = scores[bi], scores[i]
			end
			local mv = moves[i]
			local from = mv % 128
			local to = math.floor(mv / 128) % 128
			local promo = math.floor(mv / 16384)
			local quiet = pos.board[to] == 0 and promo == 0
			if quiet then
				local p = pos.board[from]
				if (p == PAWN or p == -PAWN) and pos.ep >= 0 and to == pos.ep and (to % 16) ~= (from % 16) then
					quiet = false
				end
			end
			makeMove(pos, mv)
			if inCheck(pos, -pos.side) then
				undoMove(pos, mv)
			else
				legal += 1
				pathArr[pathLen + 1] = hashKey(pos)
				local sc
				if legal == 1 then
					sc = -negamax(pos, depth - 1, -beta, -alpha, ply + 1, pathArr, pathLen + 1)
				else
					sc = -negamax(pos, depth - 1, -alpha - 1, -alpha, ply + 1, pathArr, pathLen + 1)
					if sc > alpha and sc < beta then
						sc = -negamax(pos, depth - 1, -beta, -alpha, ply + 1, pathArr, pathLen + 1)
					end
				end
				pathArr[pathLen + 1] = nil
				undoMove(pos, mv)
				if sc > bestScore then
					bestScore = sc
					bestMove = mv
					if sc > alpha then
						alpha = sc
						if alpha >= beta then
							if quiet then
								if killer1[ply] ~= mv then
									killer2[ply] = killer1[ply]
									killer1[ply] = mv
								end
								local hidx = from * 128 + to
								history[hidx] = history[hidx] + depth * depth
							end
							break
						end
					end
				end
			end
		end
		if legal == 0 then
			bestScore = chk and (-MATE + ply) or 0
		end

		local storeMove = bestMove ~= 0 and bestMove or ttMove
		local storeScore = bestScore
		if storeScore > MATE - 1000 then
			storeScore += ply
		elseif storeScore < -MATE + 1000 then
			storeScore -= ply
		end
		local flag = 0
		if bestScore <= origAlpha then
			flag = 2
		elseif bestScore >= beta then
			flag = 1
		end
		if ttKey[idx] ~= key or depth >= (ttDepth[idx] or 0) then
			ttKey[idx] = key
			ttDepth[idx] = depth
			ttFlag[idx] = flag
			ttScore[idx] = storeScore
			ttMoveArr[idx] = storeMove
		end
		return bestScore
	end

	local function prepareSearch()
		ttKey, ttDepth, ttFlag, ttScore, ttMoveArr = {}, {}, {}, {}, {}
		killer1 = table.create(160, 0)
		killer2 = table.create(160, 0)
		history = table.create(16384, 0)
		moveLists = {}
		scoreLists = {}
		path = {}
	end

	-- Engine.search(fen, { depth = 4, time = 1.0 }) -> result table or nil, err
	function Engine.search(fen, opts)
		opts = opts or {}
		local pos, err = Engine.parseFen(fen)
		if not pos then
			return nil, err
		end
		local maxDepth = math.max(1, math.floor(tonumber(opts.depth) or 4))
		local timeLimit = tonumber(opts.time) or 1.0
		local rootSide = pos.side
		local startClock = os.clock()
		prepareSearch()
		searchNodes = 0
		searchDeadline = startClock + timeLimit

		local rootMoves = Engine.legalMoves(pos)
		if #rootMoves == 0 then
			local chk = inCheck(pos, pos.side)
			return {
				uci = nil, from = nil, to = nil, promo = nil,
				score = chk and -MATE or 0, mate = chk, stalemate = not chk,
				depth = 0, nodes = 0, timeMs = (os.clock() - startClock) * 1000, pv = {}, legalCount = 0,
			}
		end

		local bestMove = rootMoves[1]
		local bestScore = -INF
		local completedDepth = 0
		local rootKey = hashKey(pos)

		for depth = 1, maxDepth do
			local work = Engine.clonePos(pos)
			path[1] = rootKey
			local ordered = {}
			for i = 1, #rootMoves do
				ordered[i] = rootMoves[i]
			end
			table.sort(ordered, function(a, b)
				if a == b then return false end
				if a == bestMove then return true end
				if b == bestMove then return false end
				return scoreOf(work, a, 0, 0, 0, 0, history) > scoreOf(work, b, 0, 0, 0, 0, history)
			end)
			local alpha, beta = -INF, INF
			local iterBest, iterScore = 0, -INF
			local ok, e = pcall(function()
				for i = 1, #ordered do
					local mv = ordered[i]
					makeMove(work, mv)
					path[2] = hashKey(work)
					local sc
					if i == 1 then
						sc = -negamax(work, depth - 1, -beta, -alpha, 1, path, 2)
					else
						sc = -negamax(work, depth - 1, -alpha - 1, -alpha, 1, path, 2)
						if sc > alpha then
							sc = -negamax(work, depth - 1, -beta, -alpha, 1, path, 2)
						end
					end
					path[2] = nil
					undoMove(work, mv)
					if sc > iterScore then
						iterScore = sc
						iterBest = mv
					end
					if sc > alpha then
						alpha = sc
					end
				end
			end)
			if not ok then
				if e ~= TIME_ERR then
					error(e, 0)
				end
				break
			end
			if iterBest ~= 0 then
				bestMove = iterBest
				bestScore = iterScore
				completedDepth = depth
				local kidx = rootKey % TT_SIZE + 1
				ttKey[kidx] = rootKey
				ttDepth[kidx] = completedDepth
				ttFlag[kidx] = 0
				ttScore[kidx] = bestScore
				ttMoveArr[kidx] = bestMove
			end
			if math.abs(bestScore) > MATE - 1000 then
				break
			end
			if os.clock() >= searchDeadline then
				break
			end
		end

		-- extract a short principal variation by walking the transposition table
		local pv = {}
		local cur = Engine.clonePos(pos)
		for _ = 1, 12 do
			local ck = hashKey(cur)
			local idx = ck % TT_SIZE + 1
			if ttKey[idx] ~= ck then break end
			local mv = ttMoveArr[idx]
			if not mv or mv == 0 then break end
			local legal = false
			for _, lm in ipairs(Engine.legalMoves(cur)) do
				if lm == mv then
					legal = true
					break
				end
			end
			if not legal then break end
			pv[#pv + 1] = moveToUci(mv)
			makeMove(cur, mv)
		end
		if pv[1] == nil then
			pv[1] = moveToUci(bestMove)
		end

		local scoreWhite = rootSide == 1 and bestScore or -bestScore
		return {
			uci = moveToUci(bestMove),
			from = sqToAlg(moveFrom(bestMove)),
			to = sqToAlg(moveTo(bestMove)),
			promo = UCI_PROMO[movePromo(bestMove)],
			score = scoreWhite,
			scoreSideToMove = bestScore,
			depth = completedDepth,
			nodes = searchNodes,
			timeMs = (os.clock() - startClock) * 1000,
			pv = pv,
			legalCount = #rootMoves,
		}
	end
end

-- 3. Game bridge: module loading, session classification, FEN resolution,
-- game-engine queries and built-in search wrapper.
-- Every live session is playable; nothing is filtered by session kind.

local Bridge = {}

do
	Bridge.PROMO_CODES = { q = 5, r = 4, b = 3, n = 2 }
	Bridge.PROMO_CHARS = { [2] = "n", [3] = "b", [4] = "r", [5] = "q" }
	Bridge.RATING = 2500
	Bridge.GAME_DEPTH = 12

	local modules = nil
	local lastLoadAttempt = -10
	local loadError = "not loaded yet"
	local warned = {}

	local function warnOnce(key, msg)
		if warned[key] then
			return
		end
		warned[key] = true
		log(msg)
	end

	local function tryRequire(container, name)
		if container == nil then
			return nil
		end
		local child = container:FindFirstChild(name)
		if not child then
			local ok, found = pcall(function()
				return container:WaitForChild(name, 1)
			end)
			if ok then
				child = found
			end
		end
		if not child then
			return nil
		end
		local ok, res = pcall(require, child)
		if ok then
			return res
		end
		warnOnce("require_" .. name, "require(" .. name .. ") failed: " .. tostring(res))
		return nil
	end

	-- Loads RoChess client modules. Returns the module table or nil + error.
	-- Safe to call every tick; retries at most once per second while missing.
	function Bridge.loadModules()
		if modules then
			return modules
		end
		if now() - lastLoadAttempt < 1.0 then
			return nil, loadError
		end
		lastLoadAttempt = now()
		local chess = ReplicatedStorage:FindFirstChild("Chess")
		local client = ReplicatedStorage:FindFirstChild("ChessClient")
		local App = client and tryRequire(client, "App") or nil
		if type(App) ~= "table" then
			loadError = "ChessClient.App not found - open RoChess! first"
			return nil, loadError
		end
		modules = {
			App = App,
			Engine = chess and tryRequire(chess, "Engine") or nil,
			Bot = chess and tryRequire(chess, "Bot") or nil,
			VortexBot = chess and tryRequire(chess, "VortexBot") or nil,
		}
		loadError = nil
		return modules
	end

	function Bridge.forceReload()
		modules = nil
		lastLoadAttempt = -10
	end

	function Bridge.getModules()
		return modules
	end

	function Bridge.getApp()
		return modules and modules.App or nil
	end

	function Bridge.getLoadError()
		return loadError
	end

	-- -----------------------------------------------------------------------
	-- Session classification (informational only - no session is blocked)
	-- -----------------------------------------------------------------------
	-- "bot"    : session kind is "bot"
	-- "online" : session kind is "online"
	-- "other"  : any other session kind
	-- "none"   : no session
	Bridge.classify = classifySession

	-- -----------------------------------------------------------------------
	-- Session helpers
	-- -----------------------------------------------------------------------
	local function sessionUcis(s)
		if type(s) == "table" and type(s.ucis) == "table" then
			return s.ucis
		end
		return nil
	end

	function Bridge.plyOf(s)
		local u = sessionUcis(s)
		return u and #u or 0
	end

	function Bridge.mySideOf(s, ply)
		local c = type(s) == "table" and s.myColor or nil
		if c == 1 then
			return 1
		elseif c ~= nil then
			return -1
		end
		if ply == nil then
			ply = Bridge.plyOf(s)
		end
		return (ply % 2 == 0) and 1 or -1
	end

	-- True only when the game itself says it is the local player's turn.
	function Bridge.isMyTurn(s, pos)
		if type(s) ~= "table" or s.over then
			return false
		end
		if type(s.isMyTurn) == "function" then
			local ok, res = pcall(function()
				return s:isMyTurn()
			end)
			if ok and type(res) == "boolean" then
				return res
			end
		end
		local ply = Bridge.plyOf(s)
		local turnSide = (ply % 2 == 0) and 1 or -1
		if type(s.myColor) == "number" then
			return turnSide == Bridge.mySideOf(s, ply)
		end
		if pos then
			return pos.side == turnSide
		end
		return false
	end

	-- -----------------------------------------------------------------------
	-- Position / FEN resolution
	-- -----------------------------------------------------------------------
	-- Returns pos, fen, source. On failure: nil, nil, errorText.
	-- Preference order:
	--   1. rebuild from session.startFen + session.ucis with the built-in engine
	--      (authoritative history, never lags behind the board)
	--   2. session.engine:getFen()
	--   3. session.fen / session.positions[#]
	function Bridge.resolvePosition(s)
		if type(s) ~= "table" then
			return nil, nil, "no session"
		end
		local ucis = sessionUcis(s)
		if type(s.startFen) == "string" and s.startFen ~= "" and ucis then
			local pos, err = Engine.fromFenAndUcis(s.startFen, ucis)
			if pos then
				return pos, Engine.toFen(pos), "history"
			end
			warnOnce("resolve_history", "Move history could not be replayed: " .. tostring(err))
		end
		local fen = nil
		local eng = s.engine
		if type(eng) == "table" and type(eng.getFen) == "function" then
			local ok, f = pcall(function()
				return eng:getFen()
			end)
			if ok and type(f) == "string" and f ~= "" then
				fen = f
			end
		end
		if not fen and type(s.fen) == "string" and s.fen ~= "" then
			fen = s.fen
		end
		if not fen and type(s.positions) == "table" and #s.positions > 0 then
			local p = s.positions[#s.positions]
			if type(p) == "string" and p ~= "" then
				fen = p
			elseif type(p) == "table" and type(p.fen) == "string" and p.fen ~= "" then
				fen = p.fen
			end
		end
		if not fen then
			return nil, nil, "no position source (startFen/ucis or FEN)"
		end
		local pos, err = Engine.parseFen(fen)
		if not pos then
			return nil, nil, "bad FEN: " .. tostring(err)
		end
		return pos, Engine.toFen(pos), "session fen"
	end

	-- Validates a UCI string against pos. Returns canonical uci, fromSq, toSq, promoPiece or nil.
	function Bridge.legalize(pos, uci)
		if type(uci) ~= "string" then
			return nil
		end
		local test = Engine.clonePos(pos)
		local mv = Engine.uciToMove(test, uci)
		if not mv then
			return nil
		end
		return Engine.moveToUci(mv), Engine.moveFrom(mv), Engine.moveTo(mv), Engine.movePromo(mv)
	end

	-- -----------------------------------------------------------------------
	-- Game engines (VortexBot / Bot), each result validated against pos
	-- -----------------------------------------------------------------------
	local function extractUci(res)
		if type(res) == "string" then
			local u = string.match(res, "^%s*([a-hA-H][1-8][a-hA-H][1-8][qrbnQRBN]?)")
			if u then
				return string.lower(u), nil, nil
			end
			return nil
		end
		if type(res) ~= "table" then
			return nil
		end
		local score = type(res.score) == "number" and res.score or (type(res.eval) == "number" and res.eval or nil)
		local depth = type(res.depth) == "number" and res.depth or nil
		for _, k in ipairs({ "best", "uci", "UCI", "move", "moveUci", "bestMove", "bestmove", "bv", "pv" }) do
			local v = res[k]
			local u, s2, d2
			if type(v) == "string" then
				u = string.match(v, "^%s*([a-hA-H][1-8][a-hA-H][1-8][qrbnQRBN]?)")
				if u then
					u = string.lower(u)
				end
			elseif type(v) == "table" then
				u, s2, d2 = extractUci(v)
			end
			if u then
				return u, score or s2, depth or d2
			end
		end
		return nil
	end

	local function makeCandidate(source, res, pos, fallbackDepth)
		local raw, score, depth = extractUci(res)
		if not raw then
			return nil
		end
		local uci, fromSq, toSq, promoPiece = Bridge.legalize(pos, raw)
		if not uci then
			warnOnce("illegal_" .. source, source .. " returned an illegal move for this position: " .. tostring(raw))
			return nil
		end
		return {
			uci = uci,
			from = Engine.sqToAlg(fromSq),
			to = Engine.sqToAlg(toSq),
			fromIdx = Engine.algToIndex64(Engine.sqToAlg(fromSq)),
			toIdx = Engine.algToIndex64(Engine.sqToAlg(toSq)),
			promo = Bridge.PROMO_CHARS[promoPiece],
			source = source,
			score = score,
			depth = depth or fallbackDepth,
		}
	end

	-- Tries the game's own engines. Returns candidate or nil, errText.
	-- valid() is polled after every yield so we bail out if the game moved on.
	function Bridge.queryGameEngines(s, pos, fen, sec, valid)
		local mods = modules
		if not mods then
			return nil, "game modules not loaded"
		end
		local depth = Bridge.GAME_DEPTH

		if mods.VortexBot and type(mods.VortexBot.analyse) == "function" then
			local ok, res = pcall(mods.VortexBot.analyse, fen, {}, sec, depth)
			if not valid() then
				return nil, "position changed"
			end
			if ok then
				local cand = makeCandidate("VortexBot.analyse", res, pos, depth)
				if cand then
					return cand
				end
			else
				warnOnce("vortex_analyse", "VortexBot.analyse failed: " .. tostring(res))
			end
		end

		if mods.Bot and type(mods.Bot.analyse) == "function" then
			local ok, res = pcall(mods.Bot.analyse, fen, {}, sec, depth)
			if not valid() then
				return nil, "position changed"
			end
			if ok then
				local cand = makeCandidate("Bot.analyse", res, pos, depth)
				if cand then
					return cand
				end
			else
				warnOnce("bot_analyse", "Bot.analyse failed: " .. tostring(res))
			end
		end

		if mods.Bot and type(mods.Bot.think) == "function" and type(s.startFen) == "string" and sessionUcis(s) then
			local ucis = cloneList(s.ucis)
			local ok, res = pcall(mods.Bot.think, s.startFen, ucis, { rating = Bridge.RATING }, {})
			if not valid() then
				return nil, "position changed"
			end
			if ok then
				local cand = makeCandidate("Bot.think", res, pos, nil)
				if cand then
					return cand
				end
			else
				warnOnce("bot_think", "Bot.think failed: " .. tostring(res))
			end
		end

		return nil, "game engines gave no usable move"
	end

	-- Built-in alpha-beta search. Returns candidate or nil, errText.
	function Bridge.builtinSearch(fen, sec)
		local cap = clamp(2 + math.floor(sec * 2 + 0.001), 3, 8)
		local res, err = Engine.search(fen, { depth = cap, time = sec })
		if not res then
			return nil, err or "search failed"
		end
		if not res.uci then
			return nil, res.stalemate and "stalemate" or "no legal moves"
		end
		return {
			uci = res.uci,
			source = "Built-in",
			score = res.scoreSideToMove,
			depth = res.depth,
			nodes = res.nodes,
			timeMs = res.timeMs,
			pv = res.pv,
			scoreWhite = res.score,
			mate = res.mate,
			stalemate = res.stalemate,
		}
	end
end

-- 4. Board interaction: hint arrow, move sending with verification, promotion popup
local Play = {}

do
	local ARROW_COLOR = Color3.fromRGB(96, 220, 140)
	local ARROW_ALPHA = 0.22
	local warnState = {}

	local function warnOnce(key, msg)
		if warnState[key] then
			return
		end
		warnState[key] = true
		log(msg)
	end

	local function squareIndex(alg)
		local E = Bridge.getModules() and Bridge.getModules().Engine or nil
		if E and type(E.algToIndex64) == "function" then
			local ok, idx = pcall(E.algToIndex64, alg)
			if ok and type(idx) == "number" then
				return idx
			end
		end
		return Engine.algToIndex64(alg)
	end

	-- -----------------------------------------------------------------------
	-- Hint arrow (any live game; callers check the session themselves)
	-- -----------------------------------------------------------------------
	function Play.drawArrow(fromAlg, toAlg)
		local App = Bridge.getApp()
		local board = App and App.board
		if not board or type(board.setArrow) ~= "function" then
			return false
		end
		local fromIdx, toIdx = squareIndex(fromAlg), squareIndex(toAlg)
		if not fromIdx or not toIdx then
			return false
		end
		local ok = pcall(function()
			board:setArrow("best", fromIdx, toIdx, ARROW_COLOR, ARROW_ALPHA)
		end)
		if not ok then
			ok = pcall(function()
				board:setArrow("best", fromIdx, toIdx, ARROW_COLOR)
			end)
		end
		if not ok then
			warnOnce("arrow", "board:setArrow failed - hint arrow unavailable")
		end
		return ok
	end

	function Play.clearArrow()
		local App = Bridge.getApp()
		local board = App and App.board
		if board and type(board.setArrow) == "function" then
			pcall(function()
				board:setArrow("best", nil)
			end)
		end
	end

	-- -----------------------------------------------------------------------
	-- Promotion popup fallback
	-- -----------------------------------------------------------------------
	local PIECE_WORDS = {
		q = { "queen" },
		r = { "rook" },
		b = { "bishop" },
		n = { "knight", "horse" },
	}

	local function buttonPiece(obj)
		local hay = string.lower(tostring(obj.Name or "") .. " " .. tostring(obj.Text or ""))
		for piece, words in pairs(PIECE_WORDS) do
			for _, w in ipairs(words) do
				if string.find(hay, w, 1, true) then
					return piece
				end
			end
		end
		return nil
	end

	local function isShown(obj)
		local cur = obj
		while cur do
			if cur.ClassName == "ScreenGui" then
				return cur.Enabled ~= false
			end
			if cur.Visible == false then
				return false
			end
			cur = cur.Parent
		end
		return true
	end

	local function hasPendingPromoState()
		local App = Bridge.getApp()
		local board = App and App.board
		for _, obj in ipairs({ board, App }) do
			if type(obj) == "table" then
				for _, field in ipairs({ "pendingPromo", "pendingPromotion", "promoting", "promo", "promotion", "awaitingPromo" }) do
					local v = obj[field]
					if v ~= nil and v ~= false then
						return true
					end
				end
			end
		end
		return false
	end

	local function clickButton(obj)
		local clicked = false
		for _, sigName in ipairs({ "MouseButton1Click", "Activated", "MouseButton1Down", "MouseButton1Up" }) do
			local ok, sig = pcall(function()
				return obj[sigName]
			end)
			if ok and sig and type(sig.Fire) == "function" then
				if pcall(function()
					sig:Fire()
				end) then
					clicked = true
				end
			end
		end
		for _, fnName in ipairs({ "Activate", "Click" }) do
			local ok, fn = pcall(function()
				return obj[fnName]
			end)
			if ok and type(fn) == "function" then
				pcall(fn, obj)
				clicked = true
			end
		end
		return clicked
	end

	-- Looks for the game's promotion picker in PlayerGui and clicks the wanted piece.
	-- check() must return true once the move registered.
	function Play.clickPromotionPopup(promoChar, check)
		local pg = LocalPlayer:FindFirstChild("PlayerGui")
		if not pg then
			return false
		end
		local ok, descendants = pcall(function()
			return pg:GetDescendants()
		end)
		if not ok or type(descendants) ~= "table" then
			return false
		end
		local groups = {}
		local loose = {}
		for _, d in ipairs(descendants) do
			if d:IsA("GuiButton") and isShown(d) then
				local screen = d
				local ours = false
				while screen do
					if screen.ClassName == "ScreenGui" then
						if screen.Name == "RoChessBotUI" then
							ours = true
						end
						break
					end
					screen = screen.Parent
				end
				local piece = (not ours) and buttonPiece(d) or nil
				if piece and d.Parent then
					local list = groups[d.Parent]
					if not list then
						list = {}
						groups[d.Parent] = list
					end
					list[#list + 1] = { obj = d, piece = piece }
					loose[#loose + 1] = { obj = d, piece = piece }
				end
			end
		end
		local picker = nil
		for _, list in pairs(groups) do
			if #list >= 2 then
				picker = list
				break
			end
		end
		if not picker then
			if hasPendingPromoState() and #loose > 0 then
				picker = loose
			else
				return false
			end
		end
		local chosen = nil
		for _, item in ipairs(picker) do
			if item.piece == promoChar then
				chosen = item
				break
			end
		end
		if not chosen then
			for _, item in ipairs(picker) do
				if item.piece == "q" then
					chosen = item
					break
				end
			end
		end
		chosen = chosen or picker[1]
		if not chosen then
			return false
		end
		local clicked = clickButton(chosen.obj)
		if not clicked then
			return false
		end
		for _ = 1, 4 do
			task.wait(0.08)
			if check() then
				return true
			end
		end
		return false
	end

	-- -----------------------------------------------------------------------
	-- Sending a move. The session is re-checked before every attempt.
	-- Returns ok:boolean, info:string (transport label or failure reason).
	-- -----------------------------------------------------------------------
	function Play.sendMove(s, best)
		local App = Bridge.getApp()
		if not App then
			return false, "App unavailable"
		end
		if type(s) ~= "table" or s.over then
			return false, "refused: session is not live"
		end
		if App.session ~= s then
			return false, "refused: session changed"
		end
		local mods = Bridge.getModules()
		local gEngine = mods and mods.Engine or nil
		local board = App.board
		local plyBefore = Bridge.plyOf(s)

		local fromIdx, toIdx = squareIndex(best.from), squareIndex(best.to)
		if not fromIdx or not toIdx then
			return false, "bad square indices"
		end
		local promoChar = best.promo
		local promoCode = promoChar and (Bridge.PROMO_CODES[promoChar] or 0) or 0

		local attempts = {}
		local function add(label, fn)
			attempts[#attempts + 1] = { label, fn }
		end

		if type(App.onBoardMove) == "function" then
			add("App.onBoardMove(local)", function()
				return App.onBoardMove(fromIdx, toIdx, promoCode, true)
			end)
			add("App.onBoardMove(remote)", function()
				return App.onBoardMove(fromIdx, toIdx, promoCode, false)
			end)
		end
		if type(App.playMove) == "function" then
			add("App.playMove", function()
				return App.playMove(best.uci)
			end)
		end
		if gEngine and type(gEngine.algToIndex64) == "function" then
			local okF, f = pcall(gEngine.algToIndex64, best.from)
			local okT, t = pcall(gEngine.algToIndex64, best.to)
			if okF and okT and type(f) == "number" and type(t) == "number" and (f ~= fromIdx or t ~= toIdx) then
				add("App.onBoardMove(game-indices)", function()
					if type(App.onBoardMove) ~= "function" then
						return false
					end
					return App.onBoardMove(f, t, promoCode, true)
				end)
			end
		end
		if board and type(board.onMove) == "function" then
			if promoChar then
				add("board.onMove(index,promo)", function()
					return board.onMove(fromIdx, toIdx, promoChar)
				end)
				add("board:onMove(index,promo)", function()
					return board:onMove(fromIdx, toIdx, promoChar)
				end)
				add("board.onMove(index,promoCode)", function()
					return board.onMove(fromIdx, toIdx, promoCode)
				end)
				add("board:onMove(index,promoCode)", function()
					return board:onMove(fromIdx, toIdx, promoCode)
				end)
				add("board.onMove(alg,promo)", function()
					return board.onMove(best.from, best.to, promoChar)
				end)
				add("board:onMove(alg,promo)", function()
					return board:onMove(best.from, best.to, promoChar)
				end)
			else
				add("board.onMove(index)", function()
					return board.onMove(fromIdx, toIdx)
				end)
				add("board:onMove(index)", function()
					return board:onMove(fromIdx, toIdx)
				end)
				add("board.onMove(alg)", function()
					return board.onMove(best.from, best.to)
				end)
				add("board:onMove(alg)", function()
					return board:onMove(best.from, best.to)
				end)
			end
		end

		local function classifyPly()
			local cur = App.session
			if cur ~= s then
				return "changed"
			end
			if Bridge.plyOf(cur) > plyBefore then
				return "moved"
			end
			return "none"
		end

		local failure = "game did not accept the move"
		for _, a in ipairs(attempts) do
			if type(s) ~= "table" or s.over or App.session ~= s then
				return false, "refused: session changed mid-move"
			end
			local ok, res = pcall(a[2])
			local sent = ok and res == true
			-- first settle window (short if the transport did not report acceptance)
			local firstPolls = sent and 6 or 2
			for i = 1, firstPolls do
				task.wait(i == 1 and 0.05 or 0.06)
				local st = classifyPly()
				if st == "moved" then
					return true, a[1]
				elseif st == "changed" then
					return false, "session changed"
				end
			end
			if sent then
				-- accepted but the board may update on a later frame/remote round trip
				for _ = 1, 8 do
					task.wait(0.06)
					local st = classifyPly()
					if st == "moved" then
						return true, a[1]
					elseif st == "changed" then
						return false, "session changed"
					end
				end
				failure = a[1] .. " reported success but the move never registered"
			elseif not ok then
				failure = a[1] .. " errored: " .. tostring(res)
				warnOnce("attempt_" .. a[1], "Move via " .. a[1] .. " errored: " .. tostring(res))
			else
				failure = a[1] .. " rejected the move"
			end
		end

		-- last resort for promotions: click the piece in the game's picker
		if promoChar and App.session == s and Bridge.plyOf(s) == plyBefore and not s.over then
			local moved = Play.clickPromotionPopup(promoChar, function()
				return App.session == s and Bridge.plyOf(s) > plyBefore
			end)
			if moved then
				return true, "promotion picker"
			end
		end

		return false, failure
	end
end

-- 5. Controller: main loop, compute/play state machine, settings, report, public API
local Bot = {}

do
	local renderErrorMsg, renderErrorAt = nil, -10
	local function renderUI()
		if not (UI and UI.render) then
			return
		end
		local ok, err = pcall(UI.render)
		if not ok then
			local msg = "UI render error: " .. tostring(err)
			if renderErrorMsg ~= msg or now() - renderErrorAt > 5 then
				renderErrorMsg = msg
				renderErrorAt = now()
				log(msg)
			end
		end
	end

	local function engineShort(id)
		if id == "builtin" then
			return "Built-in"
		elseif id == "game" then
			return "Game only"
		end
		return "Auto"
	end

	local function refreshInfo(s, kind, ply)
		local mods = Bridge.getModules()
		local choice = EngineChoices[Settings.engineIndex]
		local sec = ThinkChoices[Settings.thinkIndex]
		local avail = {}
		if mods then
			if mods.VortexBot and type(mods.VortexBot.analyse) == "function" then
				avail[#avail + 1] = "Vortex"
			end
			if mods.Bot and (type(mods.Bot.think) == "function" or type(mods.Bot.analyse) == "function") then
				avail[#avail + 1] = "Bot"
			end
		end
		avail[#avail + 1] = "Built-in"
		State.infoEngine = "Engine: " .. engineShort(choice.id) .. " | " .. string.format("%.1fs", sec) .. " | avail: " .. table.concat(avail, ", ")

		if type(s) == "table" then
			local colorName = Bridge.mySideOf(s, ply) == 1 and "White" or "Black"
			local label = kind == "bot" and "bot" or (kind == "online" and "online" or tostring(s.kind or "game"))
			State.infoGame = "Game: " .. label .. " #" .. State.gameCount .. " | you: " .. colorName .. " | ply " .. ply
		else
			State.infoGame = "Game: waiting for a game"
		end
		State.infoStats = "Played: " .. State.movesPlayed .. " moves | Games: " .. State.gameCount .. " | Errors: " .. State.errorCount
	end

	local function enrich(cand, pos)
		local uci, fromSq, toSq, promoPiece = Bridge.legalize(pos, cand.uci)
		if not uci then
			return nil
		end
		local fromAlg = Engine.sqToAlg(fromSq)
		local toAlg = Engine.sqToAlg(toSq)
		return {
			uci = uci,
			from = fromAlg,
			to = toAlg,
			fromIdx = Engine.algToIndex64(fromAlg),
			toIdx = Engine.algToIndex64(toAlg),
			promo = cand.promo or Bridge.PROMO_CHARS[promoPiece],
			source = cand.source or "engine",
			score = cand.score,
			depth = cand.depth,
			nodes = cand.nodes,
			timeMs = cand.timeMs,
			pv = cand.pv,
		}
	end

	-- Picks a move for the side to move in pos (already verified to be the
	-- local player's turn in a live game). Returns best or nil, errText.
	function Bot.computeBest(s, pos, fen)
		local mode = EngineChoices[Settings.engineIndex].id
		local sec = ThinkChoices[Settings.thinkIndex]
		local ply0 = Bridge.plyOf(s)
		local function valid()
			local App = Bridge.getApp()
			local cur = App and App.session
			return type(cur) == "table" and cur == s and not cur.over and Bridge.plyOf(cur) == ply0
		end

		if mode ~= "builtin" then
			local mods = Bridge.getModules()
			if mods then
				local cand, err = Bridge.queryGameEngines(s, pos, fen, sec, valid)
				if not valid() then
					return nil, "position changed"
				end
				if cand then
					local full = enrich(cand, pos)
					if full then
						return full
					end
				end
				if mode == "game" then
					return nil, err or "game engine gave no usable move"
				end
			elseif mode == "game" then
				return nil, "game modules unavailable for the game engine"
			end
		end

		local cand, err = Bridge.builtinSearch(fen, sec)
		if not cand then
			return nil, err or "search failed"
		end
		local full = enrich(cand, pos)
		if not full then
			return nil, "built-in move failed validation"
		end
		return full
	end

	-- -----------------------------------------------------------------------
	-- One tick of the play state machine
	-- -----------------------------------------------------------------------
	function Bot.tick()
		if State.unloaded then
			return
		end
		local mods, loadErr = Bridge.loadModules()
		if not mods then
			refreshInfo(nil, "none", 0)
			State.infoGame = "Game: waiting for RoChess modules"
			setStatus("warn", "Waiting for RoChess...", tostring(loadErr or "ChessClient.App not found"))
			return
		end
		local App = mods.App
		local s = App.session

		-- no session: idle
		if type(s) ~= "table" then
			if State.sessionRef ~= nil then
				Play.clearArrow()
				State.arrowKey = nil
			end
			State.sessionRef = nil
			State.gameToken = nil
			State.gameEnded = false
			State.lastPly = nil
			State.positionKey = nil
			State.best = nil
			State.lastAttemptKey = nil
			State.attempts = 0
			State.thinking = false
			State.forcePlay = false
			setStatus("idle", "Waiting for a game", "Start any game in RoChess.")
			refreshInfo(nil, "none", 0)
			return
		end

		local kind = classifySession(s)
		State.sessionRef = s

		local ply = Bridge.plyOf(s)
		local mySide = Bridge.mySideOf(s, ply)
		local colorName = mySide == 1 and "White" or "Black"
		local gid = tostring(s) .. "|" .. tostring(s.token or "") .. "|" .. tostring(s.startFen or "") .. "|" .. tostring(s.myColor or "")

		-- game finished
		if s.over then
			if State.gameToken ~= gid then
				State.gameToken = gid
			end
			if not State.gameEnded then
				State.gameEnded = true
				addActivity("Game #" .. State.gameCount .. " finished (you played " .. tostring(State.playedThisGame or 0) .. " moves)")
				log("Game finished. Start another game to keep playing.")
			end
			Play.clearArrow()
			State.arrowKey = nil
			State.positionKey = nil
			State.best = nil
			State.lastAttemptKey = nil
			State.attempts = 0
			State.thinking = false
			State.forcePlay = false
			refreshInfo(s, kind, ply)
			setStatus("info", "Game over", "Start another game to keep playing.")
			return
		end

		-- new game (new session, or the session object was reset)
		if State.gameToken ~= gid or State.gameEnded or (State.lastPly ~= nil and ply < State.lastPly) then
			State.gameToken = gid
			State.gameEnded = false
			State.gameCount += 1
			State.playedThisGame = 0
			Play.clearArrow()
			State.arrowKey = nil
			State.positionKey = nil
			State.best = nil
			State.lastAttemptKey = nil
			State.attempts = 0
			State.retryAt = 0
			State.nextThinkAt = 0
			State.forcePlay = false
			State.lastPlayed = nil
			State.rethinkDelay = nil
			State.infoBest = "Best: --"
			addActivity("Game #" .. State.gameCount .. " started - you are " .. colorName)
			log("Game #" .. State.gameCount .. " started - you are " .. colorName .. ". Auto Play is " .. (Settings.autoPlay and "ON" or "OFF") .. ".")
		end
		State.lastPly = ply
		refreshInfo(s, kind, ply)

		-- user is browsing an earlier position in the game viewer
		if type(s.viewPly) == "number" and s.viewPly ~= ply then
			if State.arrowKey ~= nil then
				Play.clearArrow()
				State.arrowKey = nil
			end
			setStatus("info", "Viewing an earlier position", "Return to the live position (ply " .. ply .. ") to continue.")
			return
		end

		-- opponent's turn
		if not Bridge.isMyTurn(s, nil) then
			if State.positionKey ~= nil or State.best ~= nil or State.arrowKey ~= nil then
				Play.clearArrow()
				State.arrowKey = nil
				State.positionKey = nil
				State.best = nil
				State.lastAttemptKey = nil
				State.attempts = 0
				State.retryAt = 0
				State.forcePlay = false
			end
			setStatus("info", "Waiting for opponent...", "You are " .. colorName .. " | ply " .. ply)
			return
		end

		-- my turn: rebuild the position from the game's own start FEN + move list
		local pos, fen, src = Bridge.resolvePosition(s)
		if not pos then
			setStatus("warn", "Position not readable yet", tostring(src))
			State.nextThinkAt = now() + 0.4
			return
		end
		if pos.side ~= mySide then
			setStatus("warn", "Board and move history out of sync", "Waiting for the game to settle...")
			return
		end

		local posKey = gid .. ":" .. ply
		if State.positionKey ~= posKey then
			-- new decision point
			Play.clearArrow()
			State.arrowKey = nil
			State.positionKey = posKey
			State.best = nil
			State.bestAt = 0
			State.lastAttemptKey = nil
			State.attempts = 0
			State.retryAt = 0
			State.nextThinkAt = now() + (State.rethinkDelay or 0.1)
			State.rethinkDelay = nil
			State.infoBest = "Best: thinking..."
		end

		-- paused: neither auto play nor hint arrow is enabled
		if not Settings.autoPlay and not Settings.showArrow then
			setStatus("info", "Paused", "Auto Play is off and the hint arrow is off.")
			return
		end

		-- think
		if not State.best and not State.thinking and now() >= State.nextThinkAt then
			State.thinking = true
			local arrowWanted = Settings.showArrow
			setStatus("info", "Thinking...", colorName .. " to move | " .. EngineChoices[Settings.engineIndex].label)
			renderUI()
			local best, err = Bot.computeBest(s, pos, fen)
			State.thinking = false
			if State.unloaded then
				return
			end
			local cur = App.session
			if type(cur) ~= "table" or cur ~= s or s.over or Bridge.plyOf(cur) ~= ply then
				-- game moved on while the engine was running; next tick handles it
				return
			end
			if best then
				State.best = best
				State.bestAt = now()
				local quick = State.forcePlay
				State.forcePlay = false
				State.nextPlayAt = now() + (quick and 0.05 or DelayChoices[Settings.delayIndex])
				State.attempts = 0
				State.retryAt = 0
				State.infoBest = "Best: " .. best.uci .. " (" .. describeBestShort(best) .. ")"
				addActivity("Best " .. best.uci .. " [" .. describeBestShort(best) .. "]")
				if Settings.autoPlay then
					setStatus("info", "Ready: " .. best.uci, "Playing in " .. string.format("%.1fs", DelayChoices[Settings.delayIndex]) .. " | " .. describeBest(best))
				else
					setStatus("info", "Hint: " .. best.uci, describeBest(best))
				end
				if arrowWanted and Settings.showArrow then
					if Play.drawArrow(best.from, best.to) then
						State.arrowKey = posKey
						State.arrowUci = best.uci
					end
				end
				log("Best " .. best.uci .. " via " .. describeBest(best) .. (best.pv and #best.pv > 1 and (" | pv " .. table.concat(best.pv, " ")) or ""))
			else
				State.errorCount += 1
				State.nextThinkAt = now() + 1.2
				setStatus("warn", "No move found - retrying", tostring(err or "engine error"))
				log("No move found: " .. tostring(err or "engine error"))
			end
			return
		end

		-- play (re-verify the session immediately before sending)
		if State.best and Settings.autoPlay and State.lastAttemptKey ~= posKey
			and now() >= (State.nextPlayAt or 0) and now() >= State.retryAt then
			local cur = App.session
			if type(cur) == "table" and cur == s and not cur.over and Bridge.plyOf(cur) == ply then
				local best = State.best
				State.lastAttemptKey = posKey
				setStatus("info", "Playing " .. best.uci .. "...", describeBest(best))
				renderUI()
				local ok, info = Play.sendMove(s, best)
				local cur2 = App.session
				local advanced = cur2 == s and Bridge.plyOf(cur2) > ply
				if ok or advanced then
					State.movesPlayed += 1
					State.playedThisGame += 1
					State.lastPlayed = { uci = best.uci, source = best.source, via = info }
					Play.clearArrow()
					State.arrowKey = nil
					State.infoBest = "Last: " .. best.uci .. " (" .. describeBestShort(best) .. ")"
					addActivity("Played " .. best.uci .. " via " .. tostring(info) .. " [" .. describeBestShort(best) .. "]")
					log("Played " .. best.uci .. " via " .. tostring(info) .. " [" .. describeBest(best) .. "]")
					setStatus("ok", "Played " .. best.uci, describeBest(best) .. " | via " .. tostring(info))
				else
					State.errorCount += 1
					State.attempts += 1
					State.lastAttemptKey = nil
					log("Move " .. best.uci .. " failed: " .. tostring(info))
					addActivity("Move " .. best.uci .. " failed: " .. tostring(info))
					if cur2 == s and Bridge.plyOf(cur2) == ply then
						if State.attempts >= 3 then
							State.attempts = 0
							State.best = nil
							State.positionKey = nil
							State.rethinkDelay = 0.8
							State.retryAt = 0
							State.forcePlay = false
							setStatus("warn", "Move not accepted 3 times - rethinking", tostring(info))
						else
							State.retryAt = now() + 0.6
							setStatus("warn", "Move not accepted - retrying", tostring(info) .. " (try " .. State.attempts .. "/3)")
						end
					end
				end
			end
			return
		end
	end

	-- -----------------------------------------------------------------------
	-- Settings / actions
	-- -----------------------------------------------------------------------
	function Bot.setAuto(v)
		Settings.autoPlay = v and true or false
		if Settings.autoPlay and State.best and State.positionKey and State.lastAttemptKey == State.positionKey then
			State.lastAttemptKey = nil
		end
		if Settings.autoPlay then
			State.retryAt = 0
		end
		addActivity("Auto Play " .. (Settings.autoPlay and "ON" or "OFF"))
		log("Auto Play " .. (Settings.autoPlay and "ON" or "OFF"))
		return Settings.autoPlay
	end

	function Bot.toggleAuto()
		return Bot.setAuto(not Settings.autoPlay)
	end

	function Bot.redrawArrow()
		if not Settings.showArrow or not State.best then
			return false
		end
		local App = Bridge.getApp()
		local s = App and App.session
		if type(s) ~= "table" or State.sessionRef ~= s or not State.positionKey or not State.gameToken then
			return false
		end
		local ply = Bridge.plyOf(s)
		if type(s.viewPly) == "number" and s.viewPly ~= ply then
			return false
		end
		if not Bridge.isMyTurn(s, nil) or State.positionKey ~= (State.gameToken .. ":" .. ply) then
			return false
		end
		if Play.drawArrow(State.best.from, State.best.to) then
			State.arrowKey = State.positionKey
			State.arrowUci = State.best.uci
			return true
		end
		return false
	end

	function Bot.setShowArrow(v)
		Settings.showArrow = v and true or false
		addActivity("Hint arrow " .. (Settings.showArrow and "ON" or "OFF"))
		log("Hint arrow " .. (Settings.showArrow and "ON" or "OFF"))
		if not Settings.showArrow then
			Play.clearArrow()
			State.arrowKey = nil
			State.arrowUci = nil
		else
			Bot.redrawArrow()
		end
		return Settings.showArrow
	end

	function Bot.toggleArrow()
		return Bot.setShowArrow(not Settings.showArrow)
	end

	-- Forces a fresh search for the current game position.
	function Bot.requestThink()
		local App = Bridge.getApp()
		local s = App and App.session
		if type(s) ~= "table" then
			addActivity("Think ignored: no active game")
			return false
		end
		State.best = nil
		State.positionKey = nil
		State.lastAttemptKey = nil
		State.attempts = 0
		State.retryAt = 0
		State.nextThinkAt = 0
		State.forcePlay = true
		Play.clearArrow()
		State.arrowKey = nil
		State.arrowUci = nil
		addActivity("Think now requested")
		return true
	end

	function Bot.setEngine(v)
		if type(v) == "number" then
			Settings.engineIndex = ((math.floor(v) - 1) % #EngineChoices) + 1
		elseif type(v) == "string" then
			for i, c in ipairs(EngineChoices) do
				if c.id == v then
					Settings.engineIndex = i
					break
				end
			end
		end
		State.best = nil
		State.positionKey = nil
		State.lastAttemptKey = nil
		State.attempts = 0
		State.retryAt = 0
		State.nextThinkAt = 0
		State.forcePlay = false
		Play.clearArrow()
		State.arrowKey = nil
		State.arrowUci = nil
		addActivity("Engine: " .. EngineChoices[Settings.engineIndex].label)
		log("Engine set to " .. EngineChoices[Settings.engineIndex].label)
		return EngineChoices[Settings.engineIndex].id
	end

	function Bot.cycleEngine()
		return Bot.setEngine(Settings.engineIndex % #EngineChoices + 1)
	end

	function Bot.setThink(v)
		if type(v) == "number" then
			if v >= 1 and v <= #ThinkChoices and math.floor(v) == v then
				Settings.thinkIndex = v
			else
				local bestI = 1
				for i, t in ipairs(ThinkChoices) do
					if math.abs(t - v) < math.abs(ThinkChoices[bestI] - v) then
						bestI = i
					end
				end
				Settings.thinkIndex = bestI
			end
		end
		State.best = nil
		State.positionKey = nil
		State.lastAttemptKey = nil
		State.attempts = 0
		State.retryAt = 0
		State.nextThinkAt = 0
		State.forcePlay = false
		Play.clearArrow()
		State.arrowKey = nil
		addActivity("Think time: " .. string.format("%.1fs", ThinkChoices[Settings.thinkIndex]))
		return ThinkChoices[Settings.thinkIndex]
	end

	function Bot.cycleThink()
		return Bot.setThink(Settings.thinkIndex % #ThinkChoices + 1)
	end

	function Bot.setDelay(v)
		if type(v) == "number" then
			if v >= 1 and v <= #DelayChoices and math.floor(v) == v then
				Settings.delayIndex = v
			else
				local bestI = 1
				for i, t in ipairs(DelayChoices) do
					if math.abs(t - v) < math.abs(DelayChoices[bestI] - v) then
						bestI = i
					end
				end
				Settings.delayIndex = bestI
			end
		end
		return DelayChoices[Settings.delayIndex]
	end

	function Bot.cycleDelay()
		Settings.delayIndex = Settings.delayIndex % #DelayChoices + 1
		addActivity("Move delay: " .. string.format("%.2fs", DelayChoices[Settings.delayIndex]))
		return DelayChoices[Settings.delayIndex]
	end

	-- Copies the current position FEN (or the start position when no game is active).
	function Bot.copyFen()
		local App = Bridge.getApp()
		local s = App and App.session
		local fen = Engine.START_FEN
		if type(s) == "table" then
			local pos, f, src = Bridge.resolvePosition(s)
			if not pos then
				return false, tostring(src)
			end
			fen = f
		end
		if hasClipboard() then
			pcall(setclipboard, fen)
			addActivity("FEN copied to clipboard")
			return true, fen
		end
		addActivity("Clipboard unavailable - FEN: " .. fen)
		log("FEN: " .. fen)
		return false, fen
	end

	buildReport = function()
		local mods = Bridge.getModules()
		local lines = {}
		lines[#lines + 1] = "RoChess Bot v" .. VERSION .. " - diagnostic report"
		lines[#lines + 1] = "Filter: none - plays any live game session (bot or online)"
		local kind = "none (modules not loaded)"
		local sessText = "none"
		if mods then
			local s = mods.App.session
			kind = classifySession(s)
			if kind == "none" then
				sessText = "none"
			elseif type(s) == "table" then
				local ply = Bridge.plyOf(s)
				sessText = string.format("%s game #%d | you: %s | ply %d | color=%s | over=%s", tostring(kind), State.gameCount, Bridge.mySideOf(s, ply) == 1 and "White" or "Black", ply, tostring(s.myColor), tostring(s.over))
			end
		end
		lines[#lines + 1] = "Executor: " .. executorName()
		lines[#lines + 1] = "Session: " .. kind .. " | " .. sessText
		lines[#lines + 1] = "Status: " .. tostring(State.status) .. (State.detail ~= "" and (" - " .. tostring(State.detail)) or "")
		local function modState(m, fn)
			if not m then
				return "missing"
			end
			return type(m[fn]) == "function" and "ok" or "no " .. fn
		end
		if mods then
			lines[#lines + 1] = "Modules: App=ok Engine=" .. (mods.Engine and "ok" or "missing")
				.. " Bot.think=" .. modState(mods.Bot, "think")
				.. " Bot.analyse=" .. modState(mods.Bot, "analyse")
				.. " VortexBot.analyse=" .. modState(mods.VortexBot, "analyse")
		else
			lines[#lines + 1] = "Modules: not loaded (" .. tostring(Bridge.getLoadError()) .. ")"
		end
		lines[#lines + 1] = string.format("Settings: Auto Play=%s | Engine=%s | Think=%.1fs | Delay=%.2fs | Arrow=%s",
			Settings.autoPlay and "ON" or "OFF",
			EngineChoices[Settings.engineIndex].label,
			ThinkChoices[Settings.thinkIndex],
			DelayChoices[Settings.delayIndex],
			Settings.showArrow and "ON" or "OFF")
		lines[#lines + 1] = string.format("Stats: games=%d | moves played=%d | this game=%d | errors=%d",
			State.gameCount, State.movesPlayed, State.playedThisGame or 0, State.errorCount)
		if State.best then
			lines[#lines + 1] = "Current best: " .. State.best.uci .. " (" .. describeBest(State.best) .. ")"
		else
			lines[#lines + 1] = "Current best: none"
		end
		lines[#lines + 1] = "Activity (newest last):"
		for _, a in ipairs(State.activity) do
			lines[#lines + 1] = "  " .. a
		end
		return table.concat(lines, "\n")
	end

	function Bot.copyReport()
		local text = buildReport()
		local ok = false
		if hasClipboard() then
			ok = pcall(setclipboard, text)
		end
		if type(writefile) == "function" then
			pcall(writefile, "RoChessBot_report.txt", text)
		end
		addActivity("Report " .. (ok and "copied to clipboard" or "logged to console"))
		log("\n" .. text)
		return text
	end

	function Bot.snapshot()
		local App = Bridge.getApp()
		local s = App and App.session
		local kind = classifySession(s)
		local best = State.best
		return {
			version = VERSION,
			botOnly = BOT_ONLY,
			unloaded = State.unloaded,
			kind = kind,
			status = State.status,
			tone = State.tone,
			detail = State.detail,
			autoPlay = Settings.autoPlay,
			engine = EngineChoices[Settings.engineIndex].id,
			thinkSeconds = ThinkChoices[Settings.thinkIndex],
			delaySeconds = DelayChoices[Settings.delayIndex],
			showArrow = Settings.showArrow,
			movesPlayed = State.movesPlayed,
			gameCount = State.gameCount,
			errors = State.errorCount,
			best = best and { uci = best.uci, source = best.source, depth = best.depth, score = best.score, nodes = best.nodes } or nil,
			activity = cloneList(State.activity),
		}
	end

	-- -----------------------------------------------------------------------
	-- Lifecycle
	-- -----------------------------------------------------------------------
	local connections = {}

	function Bot.track(conn)
		if conn then
			connections[#connections + 1] = conn
		end
		return conn
	end

	function Bot.unload()
		if State.unloaded then
			return
		end
		State.unloaded = true
		Settings.autoPlay = false
		Play.clearArrow()
		for _, c in ipairs(connections) do
			pcall(function()
				c:Disconnect()
			end)
		end
		connections = {}
		if UI and UI.destroy then
			pcall(UI.destroy)
		end
		log("Unloaded. Auto play stopped.")
	end

	function Bot.start()
		if State.uiReady then
			return
		end
		if UI and UI.build then
			local ok, err = pcall(UI.build)
			if ok then
				State.uiReady = true
			else
				log("UI failed to build (bot still works): " .. tostring(err))
			end
		end
		task.spawn(function()
			local errorStreak = 0
			while not State.unloaded do
				local ok, err = pcall(Bot.tick)
				if ok then
					errorStreak = 0
				else
					errorStreak += 1
					State.errorCount += 1
					local msg = "tick error: " .. tostring(err)
					if now() - (State.lastLoopErrorAt or -10) > 2 then
						State.lastLoopError = msg
						State.lastLoopErrorAt = now()
						log(msg)
						addActivity(msg)
					end
					setStatus("warn", "Recovered from an error", tostring(err))
				end
				if State.unloaded then
					break
				end
				renderUI()
				-- Slow down after an error so a broken tick can never flood the client.
				task.wait(errorStreak > 0 and 0.5 or 0.1)
			end
		end)
	end
end

-- 6. In-game window: status, game badge, toggles, settings, activity log
UI = {}

do
	local W, PAD = 308, 10
	local BODY_H = 358
	local TITLE_H = 34

	local BG = Color3.fromRGB(17, 18, 23)
	local CARD = Color3.fromRGB(26, 28, 35)
	local CARD2 = Color3.fromRGB(33, 36, 45)
	local BORDER = Color3.fromRGB(52, 57, 70)
	local TEXT = Color3.fromRGB(233, 236, 242)
	local MUTED = Color3.fromRGB(150, 158, 174)
	local GREEN = Color3.fromRGB(96, 220, 140)
	local AMBER = Color3.fromRGB(245, 180, 70)
	local RED = Color3.fromRGB(240, 90, 88)
	local BLUE = Color3.fromRGB(110, 170, 250)
	local ON_BG = Color3.fromRGB(24, 52, 38)
	local OFF_BG = CARD2
	local TONES = {
		info = { bg = Color3.fromRGB(26, 40, 58), accent = BLUE, text = Color3.fromRGB(210, 228, 255) },
		ok = { bg = ON_BG, accent = GREEN, text = Color3.fromRGB(205, 250, 218) },
		idle = { bg = CARD, accent = MUTED, text = TEXT },
		warn = { bg = Color3.fromRGB(56, 43, 18), accent = AMBER, text = Color3.fromRGB(255, 232, 176) },
	}

	local refs = {}
	local conns = {}
	local collapsed = false

	local function new(className, props, parent)
		local obj = Instance.new(className)
		if props then
			for k, v in pairs(props) do
				obj[k] = v
			end
		end
		if parent then
			obj.Parent = parent
		end
		return obj
	end

	local function makeLabel(parent, text, x, y, w, h, props)
		local p = {
			Text = text,
			Position = UDim2.fromOffset(x, y),
			Size = UDim2.fromOffset(w, h),
			BackgroundTransparency = 1,
			BorderSizePixel = 0,
			Font = Enum.Font.Gotham,
			TextSize = 12,
			TextColor3 = TEXT,
			TextXAlignment = Enum.TextXAlignment.Left,
			TextYAlignment = Enum.TextYAlignment.Center,
			TextWrapped = false,
		}
		if props then
			for k, v in pairs(props) do
				p[k] = v
			end
		end
		return new("TextLabel", p, parent)
	end

	local function makeButton(parent, text, x, y, w, h, props)
		local btn = new("TextButton", {
			Text = text,
			Position = UDim2.fromOffset(x, y),
			Size = UDim2.fromOffset(w, h),
			BackgroundColor3 = CARD2,
			BorderSizePixel = 0,
			AutoButtonColor = false,
			Font = Enum.Font.GothamMedium,
			TextSize = 12,
			TextColor3 = TEXT,
			TextXAlignment = Enum.TextXAlignment.Center,
		}, parent)
		new("UICorner", { CornerRadius = UDim.new(0, 6) }, btn)
		if props then
			for k, v in pairs(props) do
				btn[k] = v
			end
		end
		return btn
	end

	local function setToggleLook(btn, text, on)
		if not btn then
			return
		end
		btn.Text = text
		btn.TextColor3 = on and GREEN or MUTED
		btn.BackgroundColor3 = on and ON_BG or OFF_BG
	end

	function UI.build()
		if refs.gui then
			return
		end
		local pg = LocalPlayer and (LocalPlayer:FindFirstChild("PlayerGui") or LocalPlayer:WaitForChild("PlayerGui", 5))
		if not pg then
			error("PlayerGui not found")
		end
		local gui = new("ScreenGui", {
			Name = "RoChessBotUI",
			ResetOnSpawn = false,
			IgnoreGuiInset = true,
			DisplayOrder = 50,
		}, pg)
		refs.gui = gui

		local panel = new("Frame", {
			Name = "Panel",
			Size = UDim2.fromOffset(W, TITLE_H + BODY_H),
			Position = UDim2.fromOffset(16, 72),
			BackgroundColor3 = BG,
			BorderSizePixel = 0,
			Active = true,
		}, gui)
		new("UICorner", { CornerRadius = UDim.new(0, 10) }, panel)
		new("UIStroke", { Color = BORDER, Thickness = 1, Transparency = 0.2 }, panel)
		refs.panel = panel

		-- title bar -----------------------------------------------------------
		local title = new("Frame", {
			Name = "TitleBar",
			Size = UDim2.new(1, 0, 0, TITLE_H),
			BackgroundTransparency = 1,
			Active = true,
		}, panel)
		refs.title = title

		makeLabel(title, "RoChess Bot", 12, 0, 80, TITLE_H, {
			Font = Enum.Font.GothamBold,
			TextSize = 15,
			TextColor3 = TEXT,
		})
		makeLabel(title, "v" .. VERSION, 92, 2, 34, TITLE_H, {
			TextSize = 10,
			TextColor3 = MUTED,
		})
		local badge = makeLabel(title, "IDLE", 124, 9, 132, 17, {
			Font = Enum.Font.GothamBold,
			TextSize = 9,
			TextColor3 = MUTED,
			BackgroundColor3 = CARD2,
			BackgroundTransparency = 0,
			TextXAlignment = Enum.TextXAlignment.Center,
		})
		new("UICorner", { CornerRadius = UDim.new(0, 8) }, badge)
		refs.badge = badge

		local collapseBtn = makeButton(title, "-", 266, 5, 32, 24, {
			TextSize = 14,
			Font = Enum.Font.GothamBold,
		})
		refs.collapseBtn = collapseBtn

		-- body ----------------------------------------------------------------
		local body = new("Frame", {
			Name = "Body",
			Position = UDim2.fromOffset(0, TITLE_H),
			Size = UDim2.fromOffset(W, BODY_H),
			BackgroundTransparency = 1,
		}, panel)
		refs.body = body

		-- status card
		local statusCard = new("Frame", {
			Name = "StatusCard",
			Position = UDim2.fromOffset(PAD, 8),
			Size = UDim2.fromOffset(W - PAD * 2, 46),
			BackgroundColor3 = CARD,
			BorderSizePixel = 0,
		}, body)
		new("UICorner", { CornerRadius = UDim.new(0, 7) }, statusCard)
		refs.statusCard = statusCard
		local statusBar = new("Frame", {
			Name = "Accent",
			Position = UDim2.fromOffset(8, 8),
			Size = UDim2.fromOffset(4, 30),
			BackgroundColor3 = BLUE,
			BorderSizePixel = 0,
		}, statusCard)
		new("UICorner", { CornerRadius = UDim.new(0, 2) }, statusBar)
		refs.statusBar = statusBar
		refs.statusLabel = makeLabel(statusCard, "Starting...", 20, 4, W - PAD * 2 - 28, 20, {
			Font = Enum.Font.GothamBold,
			TextSize = 14,
			TextTruncate = Enum.TextTruncate.AtEnd,
		})
		refs.detailLabel = makeLabel(statusCard, "", 20, 23, W - PAD * 2 - 28, 17, {
			TextSize = 11,
			TextColor3 = MUTED,
			TextTruncate = Enum.TextTruncate.AtEnd,
		})

		-- info lines
		local infoX = 12
		local infoW = W - infoX * 2
		refs.infoGame = makeLabel(body, "Game: waiting for a game", infoX, 60, infoW, 15, {
			TextSize = 12,
			TextColor3 = TEXT,
		})
		refs.infoEngine = makeLabel(body, "Engine: --", infoX, 76, infoW, 15, {
			TextSize = 11,
			TextColor3 = MUTED,
		})
		refs.infoBest = makeLabel(body, "Best: --", infoX, 92, infoW, 16, {
			Font = Enum.Font.GothamMedium,
			TextSize = 12,
			TextColor3 = Color3.fromRGB(200, 244, 214),
		})
		refs.infoStats = makeLabel(body, "Played: 0 moves | Games: 0", infoX, 108, infoW, 15, {
			TextSize = 11,
			TextColor3 = MUTED,
		})

		-- action row
		refs.autoBtn = makeButton(body, "Auto Play: ON", 10, 130, 140, 28, {
			Font = Enum.Font.GothamBold,
			TextSize = 12,
		})
		refs.thinkNowBtn = makeButton(body, "Think Now", 156, 130, 70, 28)
		refs.arrowBtn = makeButton(body, "Arrow: ON", 232, 130, 66, 28)

		-- settings
		makeLabel(body, "SETTINGS", 12, 165, 120, 12, {
			Font = Enum.Font.GothamBold,
			TextSize = 10,
			TextColor3 = MUTED,
		})
		refs.engineBtn = makeButton(body, "Engine: Auto", 10, 180, W - 20, 26, {
			TextSize = 12,
			TextXAlignment = Enum.TextXAlignment.Left,
		})
		new("UIPadding", { PaddingLeft = UDim.new(0, 8) }, refs.engineBtn)
		refs.thinkBtn = makeButton(body, "Think: 1.5s", 10, 211, 141, 26)
		refs.delayBtn = makeButton(body, "Delay: 0.40s", 157, 211, 141, 26)

		-- activity
		makeLabel(body, "ACTIVITY", 12, 243, 120, 12, {
			Font = Enum.Font.GothamBold,
			TextSize = 10,
			TextColor3 = MUTED,
		})
		refs.act = {}
		for i = 1, 4 do
			refs.act[i] = makeLabel(body, "", 12, 257 + (i - 1) * 14, W - 24, 14, {
				TextSize = 11,
				TextColor3 = i == 4 and TEXT or MUTED,
				TextTruncate = Enum.TextTruncate.AtEnd,
			})
		end

		-- footer
		refs.copyFenBtn = makeButton(body, "Copy FEN", 10, 322, 76, 26, { TextSize = 11 })
		refs.copyReportBtn = makeButton(body, "Copy Report", 92, 322, 104, 26, { TextSize = 11 })
		refs.unloadBtn = makeButton(body, "Unload", 202, 322, 96, 26, {
			TextSize = 11,
			BackgroundColor3 = Color3.fromRGB(72, 32, 34),
			TextColor3 = Color3.fromRGB(255, 208, 208),
		})

		local function on(btn, fn)
			conns[#conns + 1] = btn.MouseButton1Click:Connect(function()
				if State.unloaded then
					return
				end
				local ok, err = pcall(fn)
				if not ok then
					log("UI action error: " .. tostring(err))
				end
				if State.unloaded then
					return
				end
				local okRender, renderErr = pcall(UI.render)
				if not okRender then
					log("UI render error: " .. tostring(renderErr))
				end
			end)
		end
		on(refs.autoBtn, function()
			Bot.toggleAuto()
		end)
		on(refs.thinkNowBtn, function()
			Bot.requestThink()
		end)
		on(refs.arrowBtn, function()
			Bot.toggleArrow()
		end)
		on(refs.engineBtn, function()
			Bot.cycleEngine()
		end)
		on(refs.thinkBtn, function()
			Bot.cycleThink()
		end)
		on(refs.delayBtn, function()
			Bot.cycleDelay()
		end)
		on(refs.copyFenBtn, function()
			Bot.copyFen()
		end)
		on(refs.copyReportBtn, function()
			Bot.copyReport()
		end)
		on(refs.unloadBtn, function()
			Bot.unload()
		end)

		-- collapse
		local function applyCollapsed()
			body.Visible = not collapsed
			panel.Size = UDim2.fromOffset(W, collapsed and TITLE_H or (TITLE_H + BODY_H))
			collapseBtn.Text = collapsed and "+" or "-"
		end
		conns[#conns + 1] = collapseBtn.MouseButton1Click:Connect(function()
			collapsed = not collapsed
			applyCollapsed()
		end)

		-- dragging
		local dragging = false
		local dragStartX, dragStartY, baseX, baseY = 0, 0, 0, 0
		conns[#conns + 1] = title.InputBegan:Connect(function(input)
			if State.unloaded or not input then
				return
			end
			local t = input.UserInputType
			if t == Enum.UserInputType.MouseButton1 or t == Enum.UserInputType.Touch then
				dragging = true
				dragStartX, dragStartY = input.Position.X, input.Position.Y
				baseX, baseY = panel.Position.X.Offset, panel.Position.Y.Offset
			end
		end)
		conns[#conns + 1] = title.InputChanged:Connect(function(input)
			if not dragging or State.unloaded or not input then
				return
			end
			local t = input.UserInputType
			if t ~= Enum.UserInputType.MouseMovement and t ~= Enum.UserInputType.Touch then
				return
			end
			local dx = input.Position.X - dragStartX
			local dy = input.Position.Y - dragStartY
			panel.Position = UDim2.fromOffset(clamp(baseX + dx, 40 - W, 4000), clamp(baseY + dy, 0, 3000))
		end)
		conns[#conns + 1] = UserInputService.InputEnded:Connect(function(input)
			if not input then
				return
			end
			local t = input.UserInputType
			if t == Enum.UserInputType.MouseButton1 or t == Enum.UserInputType.Touch then
				dragging = false
			end
		end)

		-- End key toggles Auto Play as a backup (works in any executor with key events)
		conns[#conns + 1] = UserInputService.InputBegan:Connect(function(input, gameProcessed)
			if State.unloaded or gameProcessed or not input then
				return
			end
			if input.KeyCode == Enum.KeyCode.End then
				local ok, err = pcall(function()
					Bot.toggleAuto()
					UI.render()
				end)
				if not ok then
					log("Key action error: " .. tostring(err))
				end
			end
		end)

		applyCollapsed()
		UI.render()
	end

	function UI.render()
		if not refs.gui or State.unloaded then
			return
		end
		local tone = TONES[State.tone] or TONES.idle
		refs.statusLabel.Text = tostring(State.status)
		refs.statusLabel.TextColor3 = tone.text
		refs.detailLabel.Text = tostring(State.detail)
		refs.detailLabel.TextColor3 = tone.text
		refs.statusBar.BackgroundColor3 = tone.accent
		refs.statusCard.BackgroundColor3 = tone.bg

		refs.infoGame.Text = State.infoGame
		refs.infoEngine.Text = State.infoEngine
		refs.infoBest.Text = State.infoBest
		refs.infoStats.Text = State.infoStats

		local App = Bridge.getApp()
		local s = App and App.session
		local kind = classifySession(s)
		if kind == "none" then
			refs.badge.Text = "IDLE"
			refs.badge.TextColor3 = MUTED
			refs.badge.BackgroundColor3 = CARD2
		elseif kind == "bot" then
			refs.badge.Text = "BOT GAME"
			refs.badge.TextColor3 = GREEN
			refs.badge.BackgroundColor3 = ON_BG
		elseif kind == "online" then
			refs.badge.Text = "ONLINE GAME"
			refs.badge.TextColor3 = BLUE
			refs.badge.BackgroundColor3 = Color3.fromRGB(26, 40, 58)
		else
			refs.badge.Text = "GAME ACTIVE"
			refs.badge.TextColor3 = GREEN
			refs.badge.BackgroundColor3 = ON_BG
		end

		setToggleLook(refs.autoBtn, "Auto Play: " .. (Settings.autoPlay and "ON" or "OFF"), Settings.autoPlay)
		setToggleLook(refs.arrowBtn, "Arrow: " .. (Settings.showArrow and "ON" or "OFF"), Settings.showArrow)
		refs.engineBtn.Text = "Engine: " .. EngineChoices[Settings.engineIndex].label
		refs.thinkBtn.Text = string.format("Think: %.1fs", ThinkChoices[Settings.thinkIndex])
		refs.delayBtn.Text = string.format("Delay: %.2fs", DelayChoices[Settings.delayIndex])

		local n = #State.activity
		for i = 1, #refs.act do
			local idx = n - #refs.act + i
			refs.act[i].Text = idx >= 1 and State.activity[idx] or ""
		end
	end

	function UI.destroy()
		for _, c in ipairs(conns) do
			pcall(function()
				c:Disconnect()
			end)
		end
		conns = {}
		if refs.gui then
			pcall(function()
				refs.gui:Destroy()
			end)
		end
		refs = {}
	end
end

-- 7. Public API and startup
do
	-- Refuse to start a half-built copy instead of spamming runtime errors.
	local missing = {}
	local function need(label, value)
		if type(value) ~= "function" then
			missing[#missing + 1] = label
		end
	end
	need("classifySession", classifySession)
	need("buildReport", buildReport)
	for _, name in ipairs({
		"loadModules", "getModules", "getApp", "getLoadError", "classify", "plyOf",
		"mySideOf", "isMyTurn", "resolvePosition", "legalize", "queryGameEngines", "builtinSearch",
	}) do
		need("Bridge." .. name, Bridge[name])
	end
	for _, name in ipairs({
		"tick", "computeBest", "snapshot", "setAuto", "toggleAuto", "setShowArrow", "toggleArrow",
		"requestThink", "setEngine", "cycleEngine", "setThink", "cycleThink", "setDelay",
		"cycleDelay", "copyFen", "copyReport", "unload", "start",
	}) do
		need("Bot." .. name, Bot[name])
	end
	for _, name in ipairs({ "drawArrow", "clearArrow", "sendMove", "clickPromotionPopup" }) do
		need("Play." .. name, Play[name])
	end
	for _, name in ipairs({ "build", "render", "destroy" }) do
		need("UI." .. name, UI[name])
	end
	for _, name in ipairs({
		"parseFen", "toFen", "legalMoves", "applyMove", "fromFenAndUcis", "search",
		"uciToMove", "sqToAlg", "algToIndex64",
	}) do
		need("Engine." .. name, Engine[name])
	end

	if #missing > 0 then
		log("Startup aborted - internal functions missing: " .. table.concat(missing, ", "))
	else
		-- Re-executing the script cleanly replaces the previous instance.
		if _G.RoChessBot and type(_G.RoChessBot.unload) == "function" then
			pcall(_G.RoChessBot.unload)
		end

		_G.RoChessBot = {
			version = VERSION,
			botOnly = BOT_ONLY,
			getState = Bot.snapshot,
			getReport = buildReport,
			setAuto = Bot.setAuto,
			toggleAuto = Bot.toggleAuto,
			setShowArrow = Bot.setShowArrow,
			toggleArrow = Bot.toggleArrow,
			setEngine = Bot.setEngine,
			cycleEngine = Bot.cycleEngine,
			setThink = Bot.setThink,
			cycleThink = Bot.cycleThink,
			setDelay = Bot.setDelay,
			cycleDelay = Bot.cycleDelay,
			think = Bot.requestThink,
			copyFen = Bot.copyFen,
			copyReport = Bot.copyReport,
			unload = Bot.unload,
		}

		log("v" .. VERSION .. " loaded - playing any game session. Start a game; use the window to change settings.")
		local ok, err = pcall(Bot.start)
		if not ok then
			log("Startup error: " .. tostring(err))
		end
	end
end
