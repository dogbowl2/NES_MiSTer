library IEEE;
use IEEE.std_logic_1164.all;  
use IEEE.numeric_std.all;     

entity statemanager is
   generic
   (
      Softmap_SaveState_ADDR   : integer; -- 2Mbyte Data per manual Savestate slot (0x3E000000)
      Softmap_Rewind_ADDR      : integer  -- 64Mbyte Rewind Ring Buffer (0x38000000..0x3BFFFFFF)
   );
   port 
   (
      clk                 : in    std_logic; 
      reset               : in    std_logic;

      rewind_on           : in    std_logic;
      rewind_active       : in    std_logic;
      rewind_cadence      : in    std_logic_vector(1 downto 0); -- 00:250ms, 01:100ms, 10:500ms
      rewind_large        : in    std_logic;                    -- 0:512x128K, 1:128x512K
      
      savestate_number    : in    integer;
      save                : in    std_logic;  
      load                : in    std_logic;
      
      sleep_rewind        : out   std_logic := '0';
      frame_top           : in    std_logic;
      vblank              : in    std_logic;
      corepaused          : in    std_logic;
      
      request_savestate   : out   std_logic := '0';
      request_loadstate   : out   std_logic := '0';
      request_is_rewind   : out   std_logic := '0';
      request_address     : out   integer;
      request_busy        : in    std_logic;

      rewind_level        : out   std_logic_vector(7 downto 0) := (others => '0')
   );
end entity;

architecture arch of statemanager is

   constant SAVESTATESIZE      : integer := 16#80000#;  -- 524288 Dwords = 2 Mbyte (manual slots)
   constant REWIND_SLOT_SMALL  : integer := 16#8000#;   --  32768 Dwords = 128 Kbyte (x512 = 64 MB)
   constant REWIND_SLOT_LARGE  : integer := 16#20000#;  -- 131072 Dwords = 512 Kbyte (x128 = 64 MB)
   constant MAX_REWIND_COUNT   : integer := 512;

   -- Capture timers @ 21.477272 MHz master clock
   constant CAPTURE_250MS      : integer :=  5369318;   -- 4 Hz  (~128 s in 512 slots)
   constant CAPTURE_100MS      : integer :=  2147727;   -- 10 Hz (~51 s in 512 slots)
   constant CAPTURE_500MS      : integer := 10738636;   -- 2 Hz  (~256 s in 512 slots)

   -- Post-frame visual pacing hold during rewind (Progressive Ease-In, 3 stages):
   -- Each reverse step has ~26 ms fixed overhead (~9 ms load + ~17 ms 1-frame render).
   -- Stage 1 (~first 2s held): ~1.0x-1.5x real-time for pinpoint timing
   -- Stage 2 (~2-4s held):     medium cruise (~1.5x-2.5x)
   -- Stage 3 (~4s+ held):      fast scrub (~2.2x-4.0x) for long rewinds
   constant HOLD_250_S1        : integer :=  4832386;   -- ~225 ms -> ~4 FPS  (1.0x @ 250ms)
   constant HOLD_250_S2        : integer :=  2469886;   -- ~115 ms -> ~7 FPS  (1.8x @ 250ms)
   constant HOLD_250_S3        : integer :=  1589318;   --  ~74 ms -> ~10 FPS (2.5x @ 250ms)

   constant HOLD_100_S1        : integer :=  1589318;   --  ~74 ms -> ~10 FPS (1.0x @ 100ms)
   constant HOLD_100_S2        : integer :=   859091;   --  ~40 ms -> ~15 FPS (1.5x @ 100ms)
   constant HOLD_100_S3        : integer :=   429545;   --  ~20 ms -> ~22 FPS (2.2x @ 100ms)

   constant HOLD_500_S1        : integer :=  6550568;   -- ~305 ms -> ~3 FPS  (1.5x @ 500ms)
   constant HOLD_500_S2        : integer :=  3758523;   -- ~175 ms -> ~5 FPS  (2.5x @ 500ms)
   constant HOLD_500_S3        : integer :=  2147727;   -- ~100 ms -> ~8 FPS  (4.0x @ 500ms)

   type t_rew_state is
   (
      REW_IDLE,
      REW_ISSUE_LOAD,
      REW_WAIT_LOAD,
      REW_WAIT_UNPAUSE,
      REW_RENDER_ONE,
      REW_HOLD_FRAME
   );
   signal rew_state            : t_rew_state := REW_IDLE;

   signal save_1               : std_logic := '0';
   signal load_1               : std_logic := '0';
   signal save_buffer          : std_logic := '0';
   signal load_buffer          : std_logic := '0';
   signal req_wait_busy        : std_logic := '0';
   
   signal rewind_enabled       : std_logic := '0';
   signal rewind_active_1      : std_logic := '0';
   signal rewind_large_1       : std_logic := '0';
   signal rewind_cadence_1     : std_logic_vector(1 downto 0) := "00";
   signal seen_active          : std_logic := '0';
   
   signal timer_rewind         : integer range 0 to CAPTURE_500MS := 0;
   signal hold_timer           : integer range 0 to HOLD_500_S1 := 0;
   signal rew_steps            : integer range 0 to 63 := 0;
   signal savestatecount       : integer range 0 to MAX_REWIND_COUNT := 0;
   signal savestatepos         : integer range 0 to MAX_REWIND_COUNT - 1 := 0;
   
   signal vblank_1             : std_logic := '0';

   signal max_slots            : integer range 128 to MAX_REWIND_COUNT;
   signal time_capture_val     : integer range CAPTURE_100MS to CAPTURE_500MS;
   signal hold_limit_val       : integer range HOLD_100_S3 to HOLD_500_S1;
   signal rewind_slot_addr     : integer;

begin 

   max_slots <= 128 when rewind_large = '1' else 512;

   -- Constant power-of-2 stride multiplies synthesize to pure wire shifts (0 DSP blocks)
   rewind_slot_addr <= Softmap_Rewind_ADDR + (savestatepos * REWIND_SLOT_LARGE) when rewind_large = '1' else
                       Softmap_Rewind_ADDR + (savestatepos * REWIND_SLOT_SMALL);

   time_capture_val <= CAPTURE_100MS when rewind_cadence = "01" else
                       CAPTURE_500MS when rewind_cadence = "10" else
                       CAPTURE_250MS;

   -- Progressive ease-in hold time based on consecutive rewind steps taken while holding R
   process (rewind_cadence, rew_steps)
   begin
      if (rewind_cadence = "01") then       -- 100 ms cadence
         if (rew_steps < 16) then
            hold_limit_val <= HOLD_100_S1;
         elsif (rew_steps < 32) then
            hold_limit_val <= HOLD_100_S2;
         else
            hold_limit_val <= HOLD_100_S3;
         end if;
      elsif (rewind_cadence = "10") then    -- 500 ms cadence
         if (rew_steps < 6) then
            hold_limit_val <= HOLD_500_S1;
         elsif (rew_steps < 12) then
            hold_limit_val <= HOLD_500_S2;
         else
            hold_limit_val <= HOLD_500_S3;
         end if;
      else                                  -- 250 ms cadence (default)
         if (rew_steps < 8) then
            hold_limit_val <= HOLD_250_S1;
         elsif (rew_steps < 16) then
            hold_limit_val <= HOLD_250_S2;
         else
            hold_limit_val <= HOLD_250_S3;
         end if;
      end if;
   end process;

   -- True ring-buffer fill bar: scales savestatecount / max_slots directly to 0..160 px
   -- Uses pure wire shifts + 1 adder (0 DSP blocks):
   --   512 slots: (c * 160) / 512 = (c * 5) >> 4
   --   128 slots: (c * 160) / 128 = (c * 5) >> 2
   process (clk)
      variable c_u   : unsigned(9 downto 0);
      variable c5_u  : unsigned(11 downto 0);
      variable px_u  : unsigned(7 downto 0);
   begin
      if rising_edge(clk) then
         if (reset = '1' or rewind_on = '0' or savestatecount <= 1) then
            rewind_level <= x"00";
         elsif (savestatecount >= max_slots) then
            rewind_level <= x"A0"; -- 160 px (100% full ring buffer)
         else
            c_u  := to_unsigned(savestatecount - 1, 10);
            c5_u := (c_u & "00") + ("00" & c_u);
            if (rewind_large = '1') then
               px_u := c5_u(9 downto 2);
            else
               px_u := c5_u(11 downto 4);
            end if;
            if (px_u = to_unsigned(0, 8)) then
               rewind_level <= x"01"; -- Show 1-px sliver whenever >=1 step is buffered
            elsif (px_u > to_unsigned(160, 8)) then
               rewind_level <= x"A0";
            else
               rewind_level <= std_logic_vector(px_u);
            end if;
         end if;
      end if;
   end process;

   -- Main savestate + frame-synchronized rewind FSM
   process (clk)
   begin
      if rising_edge(clk) then
      
         request_savestate <= '0';
         request_loadstate <= '0';

         -- Clear 1-cycle request guard once savestates acknowledges busy
         if (request_busy = '1') then
            req_wait_busy <= '0';
         end if;
 
         vblank_1         <= vblank;
         rewind_active_1  <= rewind_active;
         rewind_large_1   <= rewind_large;
         rewind_cadence_1 <= rewind_cadence;
      
         save_1 <= save; 
         if (save = '1' and save_1 = '0') then
            save_buffer <= '1';
         end if;
         
         load_1 <= load;
         if (load = '1' and load_1 = '0') then
            load_buffer <= '1';
         end if;
         
         if (reset = '1') then
            rewind_enabled <= '0';
            savestatecount <= 0;
            savestatepos   <= 0;
            rew_steps      <= 0;
            rew_state      <= REW_IDLE;
            sleep_rewind   <= '0';
            timer_rewind   <= 0;
            req_wait_busy  <= '0';
         else
            if (rewind_on = '0' or rewind_large /= rewind_large_1 or rewind_cadence /= rewind_cadence_1) then
               rewind_enabled <= '0';
               savestatecount <= 0;
               savestatepos   <= 0;
               rew_steps      <= 0;
               rew_state      <= REW_IDLE;
               sleep_rewind   <= '0';
               timer_rewind   <= 0;
            end if;

            -- Background capture interval timer (runs only during normal play)
            if (rewind_on = '0' or rew_state /= REW_IDLE or rewind_active = '1') then
               timer_rewind <= 0;
            elsif (timer_rewind < time_capture_val) then
               timer_rewind <= timer_rewind + 1;
            end if;

            case rew_state is

               when REW_IDLE =>
                  sleep_rewind <= '0';

                  if (request_busy = '0' and req_wait_busy = '0') then
                     -- Manual save/load slots (0x3E000000) always have top priority (even if rewind_on = '0')
                     if (save_buffer = '1') then
                        request_address   <= Softmap_SaveState_ADDR + (savestate_number * SAVESTATESIZE);
                        request_is_rewind <= '0';
                        request_savestate <= '1';
                        req_wait_busy     <= '1';
                        save_buffer       <= '0';
                     elsif (load_buffer = '1') then
                        request_address   <= Softmap_SaveState_ADDR + (savestate_number * SAVESTATESIZE);
                        request_is_rewind <= '0';
                        request_loadstate <= '1';
                        req_wait_busy     <= '1';
                        load_buffer       <= '0';
                        rewind_enabled    <= '0';
                        savestatecount    <= 0;
                        savestatepos      <= 0;
                        rew_steps         <= 0;
                     elsif (rewind_on = '1' and rewind_enabled = '0') then
                        request_address   <= Softmap_Rewind_ADDR;
                        request_is_rewind <= '1';
                        request_savestate <= '1';
                        req_wait_busy     <= '1';
                        rewind_enabled    <= '1';
                        timer_rewind      <= 0;
                        savestatecount    <= 1;
                        savestatepos      <= 1;
                        rew_steps         <= 0;
                     elsif (rewind_on = '1' and rewind_enabled = '1' and rewind_active = '1') then
                        rew_steps <= 0; -- Start every rewind hold in Stage 1 (precise 1.0x)
                        if (savestatecount > 1) then
                           savestatecount <= savestatecount - 1;
                           if (savestatepos > 0) then
                              savestatepos <= savestatepos - 1;
                           else
                              savestatepos <= max_slots - 1;
                           end if;
                           rew_state <= REW_ISSUE_LOAD;
                        else
                           -- Already at oldest frame; freeze peacefully while button held
                           sleep_rewind <= '1';
                           hold_timer   <= 0;
                           rew_state    <= REW_HOLD_FRAME;
                        end if;
                     elsif (rewind_on = '1' and rewind_enabled = '1' and rewind_active = '0' and timer_rewind >= time_capture_val) then
                        request_address   <= rewind_slot_addr;
                        request_is_rewind <= '1';
                        request_savestate <= '1';
                        req_wait_busy     <= '1';
                        timer_rewind      <= 0;
                        if (savestatecount < max_slots) then
                           savestatecount <= savestatecount + 1;
                        end if;
                        if (savestatepos < (max_slots - 1)) then
                           savestatepos <= savestatepos + 1;
                        else
                           savestatepos <= 0;
                        end if;
                     end if;
                  end if;

               when REW_ISSUE_LOAD =>
                  -- Keep sleep_rewind asserted across load handoff so core never unpauses prematurely
                  sleep_rewind <= '1';
                  if (request_busy = '0' and req_wait_busy = '0') then
                     request_address   <= rewind_slot_addr;
                     request_is_rewind <= '1';
                     request_loadstate <= '1';
                     req_wait_busy     <= '1';
                     rew_state         <= REW_WAIT_LOAD;
                  end if;

               when REW_WAIT_LOAD =>
                  -- Once savestates asserts request_busy (and sleep_savestate), hand pause control over
                  if (request_busy = '1') then
                     sleep_rewind <= '0';
                  elsif (req_wait_busy = '0') then
                     -- Load finished! Wait for core to unpause and draw 1 clean frame
                     seen_active <= '0';
                     rew_state   <= REW_WAIT_UNPAUSE;
                  end if;

               when REW_WAIT_UNPAUSE =>
                  sleep_rewind <= '0';
                  if (rewind_active = '0' or rewind_on = '0') then
                     rew_state <= REW_IDLE;
                  elsif (corepaused = '0') then
                     seen_active <= '0';
                     rew_state   <= REW_RENDER_ONE;
                  end if;

               when REW_RENDER_ONE =>
                  sleep_rewind <= '0';
                  if (rewind_active = '0' or rewind_on = '0') then
                     rew_state <= REW_IDLE;
                  else
                     -- Wait until PPU passes scanline 0 (frame_top=1) and finishes rendering all
                     -- 240 active scanlines into the frame-hold BRAM (vblank rise at scanline 241,
                     -- cycle 269). Gating on frame_top prevents false-triggering when a snapshot
                     -- was captured early in VBlank (scanline 241, cycle < 269 where vblank is still 0).
                     if (frame_top = '1') then
                        seen_active <= '1';
                     end if;
                     if (seen_active = '1' and vblank = '1' and vblank_1 = '0') then
                        sleep_rewind <= '1';
                        hold_timer   <= 0;
                        rew_state    <= REW_HOLD_FRAME;
                     end if;
                  end if;

               when REW_HOLD_FRAME =>
                  sleep_rewind <= '1';
                  if (rewind_active = '0' or rewind_on = '0') then
                     sleep_rewind <= '0';
                     rew_state    <= REW_IDLE;
                  elsif (savestatecount > 1) then
                     if (hold_timer >= hold_limit_val) then
                        if (rew_steps < 63) then
                           rew_steps <= rew_steps + 1;
                        end if;
                        savestatecount <= savestatecount - 1;
                        if (savestatepos > 0) then
                           savestatepos <= savestatepos - 1;
                        else
                           savestatepos <= max_slots - 1;
                        end if;
                        rew_state <= REW_ISSUE_LOAD;
                     else
                        hold_timer <= hold_timer + 1;
                     end if;
                  end if;

            end case;
         end if;

      end if;
   end process;

end architecture;
