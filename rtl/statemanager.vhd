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
      vsync               : in    std_logic;  
      vblank              : in    std_logic;
      corepaused          : in    std_logic;
      
      request_savestate   : out   std_logic := '0';
      request_loadstate   : out   std_logic := '0';
      request_is_rewind   : out   std_logic := '0';
      request_address     : out   integer;
      request_busy        : in    std_logic;

      rewind_level        : out   std_logic_vector(7 downto 0) := (others => '0');
      dbg_pos             : out   std_logic_vector(7 downto 0) := (others => '0');
      dbg_timer_hi        : out   std_logic_vector(3 downto 0) := (others => '0')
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

   -- Post-frame visual pacing hold during rewind (frame-hold BRAM drives continuous 60 Hz HDMI)
   constant HOLD_250MS         : integer :=  1073864;   -- ~50 ms -> ~10 FPS smooth scrub
   constant HOLD_100MS         : integer :=   715909;   -- ~33 ms -> ~12-13 FPS smooth scrub
   constant HOLD_500MS         : integer :=  1431818;   -- ~67 ms -> ~9 FPS smooth scrub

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
   signal hold_timer           : integer range 0 to HOLD_500MS := 0;
   signal savestatecount       : integer range 0 to MAX_REWIND_COUNT := 0;
   signal savestatepos         : integer range 0 to MAX_REWIND_COUNT - 1 := 0;
   signal rewind_peak          : integer range 2 to MAX_REWIND_COUNT := 2;
   
   signal vsync_1              : std_logic := '0';
   signal vblank_1             : std_logic := '0';

   signal max_slots            : integer range 128 to MAX_REWIND_COUNT;
   signal time_capture_val     : integer range CAPTURE_100MS to CAPTURE_500MS;
   signal hold_limit_val       : integer range HOLD_100MS to HOLD_500MS;
   signal rewind_slot_addr     : integer;
   signal savestatepos_u       : unsigned(8 downto 0);
   signal timer_rewind_u       : unsigned(23 downto 0);

   -- 8-cycle shift-subtract divider for exact 0..160 px bar scaling (0 DSP blocks)
   signal div_busy             : std_logic := '0';
   signal div_bit              : integer range 0 to 7 := 0;
   signal div_rem              : unsigned(16 downto 0) := (others => '0');
   signal div_sden             : unsigned(16 downto 0) := (others => '0');
   signal div_q                : unsigned(7 downto 0) := (others => '0');
   signal div_last_cnt         : integer range 0 to MAX_REWIND_COUNT := 0;
   signal div_last_peak        : integer range 2 to MAX_REWIND_COUNT := 2;

begin 

   max_slots <= 128 when rewind_large = '1' else 512;

   savestatepos_u <= to_unsigned(savestatepos, 9);
   timer_rewind_u <= to_unsigned(timer_rewind, 24);
   dbg_pos        <= std_logic_vector(savestatepos_u(7 downto 0));
   dbg_timer_hi   <= std_logic_vector(timer_rewind_u(20 downto 17)) when rewind_cadence = "01" else
                     std_logic_vector(timer_rewind_u(23 downto 20)) when rewind_cadence = "10" else
                     std_logic_vector(timer_rewind_u(22 downto 19));

   -- Constant power-of-2 stride multiplies synthesize to pure wire shifts (0 DSP blocks)
   rewind_slot_addr <= Softmap_Rewind_ADDR + (savestatepos * REWIND_SLOT_LARGE) when rewind_large = '1' else
                       Softmap_Rewind_ADDR + (savestatepos * REWIND_SLOT_SMALL);

   time_capture_val <= CAPTURE_100MS when rewind_cadence = "01" else
                       CAPTURE_500MS when rewind_cadence = "10" else
                       CAPTURE_250MS;

   hold_limit_val   <= HOLD_100MS    when rewind_cadence = "01" else
                       HOLD_500MS    when rewind_cadence = "10" else
                       HOLD_250MS;

   -- Bar level computation: scales (savestatecount - 1) / (rewind_peak - 1) to 0..160 pixels
   process (clk)
      variable c1_u    : unsigned(9 downto 0);
      variable p1_u    : unsigned(9 downto 0);
      variable next_q  : unsigned(7 downto 0);
   begin
      if rising_edge(clk) then
         if (reset = '1' or rewind_on = '0') then
            div_busy      <= '0';
            rewind_level  <= (others => '0');
            div_last_cnt  <= 0;
            div_last_peak <= 2;
         elsif (div_busy = '1') then
            next_q := div_q;
            if (div_rem >= div_sden) then
               div_rem <= div_rem - div_sden;
               next_q(div_bit) := '1';
            end if;
            div_q    <= next_q;
            div_sden <= '0' & div_sden(16 downto 1);
            if (div_bit = 0) then
               div_busy     <= '0';
               rewind_level <= std_logic_vector(next_q);
            else
               div_bit <= div_bit - 1;
            end if;
         elsif (savestatecount /= div_last_cnt or rewind_peak /= div_last_peak) then
            div_last_cnt  <= savestatecount;
            div_last_peak <= rewind_peak;
            if (savestatecount <= 1) then
               rewind_level <= x"00";
            elsif (savestatecount >= rewind_peak) then
               rewind_level <= x"A0"; -- 160 px (100%)
            else
               c1_u     := to_unsigned(savestatecount - 1, 10);
               p1_u     := to_unsigned(rewind_peak - 1, 10);
               -- num = (savestatecount - 1) * 160 = (c1 << 7) + (c1 << 5)
               div_rem  <= (c1_u & "0000000") + ("00" & c1_u & "00000");
               div_sden <= p1_u & "0000000";
               div_q    <= (others => '0');
               div_bit  <= 7;
               div_busy <= '1';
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
 
         vsync_1          <= vsync;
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
            rewind_peak    <= 2;
            rew_state      <= REW_IDLE;
            sleep_rewind   <= '0';
            timer_rewind   <= 0;
            req_wait_busy  <= '0';
         else
            if (rewind_on = '0' or rewind_large /= rewind_large_1 or rewind_cadence /= rewind_cadence_1) then
               rewind_enabled <= '0';
               savestatecount <= 0;
               savestatepos   <= 0;
               rewind_peak    <= 2;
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
                        rewind_peak       <= 2;
                     elsif (rewind_on = '1' and rewind_enabled = '0') then
                        request_address   <= Softmap_Rewind_ADDR;
                        request_is_rewind <= '1';
                        request_savestate <= '1';
                        req_wait_busy     <= '1';
                        rewind_enabled    <= '1';
                        timer_rewind      <= 0;
                        savestatecount    <= 1;
                        savestatepos      <= 1;
                        rewind_peak       <= 2;
                     elsif (rewind_on = '1' and rewind_enabled = '1' and rewind_active = '1') then
                        -- Latch current history depth as 100% bar reference whenever entering rewind from play
                        if (savestatecount > 2) then
                           rewind_peak <= savestatecount;
                        else
                           rewind_peak <= 2;
                        end if;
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
                     -- Wait until PPU renders 1 complete active frame (vblank=0 -> vblank rise at
                     -- scanline 241) into the 256x240 frame-hold BRAM, then pause cleanly in VBlank.
                     -- Because HDMI_FREEZE stays 0, ascal & CRT/VGA display every frame seamlessly.
                     if (vblank = '0') then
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
