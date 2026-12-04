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

   -- Timers @ 21.477272 MHz master clock
   constant CAPTURE_250MS      : integer :=  5369318;   -- 4 Hz  (~128 s in 512 slots)
   constant CAPTURE_100MS      : integer :=  2147727;   -- 10 Hz (~51 s in 512 slots)
   constant CAPTURE_500MS      : integer := 10738636;   -- 2 Hz  (~256 s in 512 slots)

   constant STEP_100MS         : integer :=  2147727;   -- 10 steps/s (~2.5x reverse @ 250ms)
   constant STEP_67MS          : integer :=  1431818;   -- 15 steps/s (~1.5x reverse @ 100ms)
   constant STEP_167MS         : integer :=  3579545;   --  6 steps/s (~3.0x reverse @ 500ms)

   signal save_1               : std_logic := '0';
   signal load_1               : std_logic := '0';
   signal save_buffer          : std_logic := '0';
   signal load_buffer          : std_logic := '0';
   
   signal rewind_enabled       : std_logic := '0';
   signal rewind_load_next     : std_logic := '0';
   signal rewind_active_1      : std_logic := '0';
   signal rewind_large_1       : std_logic := '0';
   signal rewind_cadence_1     : std_logic_vector(1 downto 0) := "00";
   
   signal timer_rewind         : integer range 0 to CAPTURE_500MS := 0;
   signal rewind_slow          : integer range 0 to STEP_167MS := 0;
   signal savestatecount       : integer range 0 to MAX_REWIND_COUNT := 0;
   signal savestatepos         : integer range 0 to MAX_REWIND_COUNT - 1 := 0;
   
   signal vsync_counter        : integer range 0 to 2 := 0;
   signal vsync_1              : std_logic := '0';

   signal max_slots            : integer range 128 to MAX_REWIND_COUNT;
   signal time_capture_val     : integer range CAPTURE_100MS to CAPTURE_500MS;
   signal time_rewind_val      : integer range STEP_67MS to STEP_167MS;
   signal rewind_slot_addr     : integer;

   signal count_u              : unsigned(9 downto 0);
   signal count_x5             : unsigned(12 downto 0);

begin 

   max_slots   <= 128 when rewind_large = '1' else 512;

   -- Constant power-of-2 stride multiplies synthesize to pure wire shifts (0 DSP blocks)
   rewind_slot_addr <= Softmap_Rewind_ADDR + (savestatepos * REWIND_SLOT_LARGE) when rewind_large = '1' else
                       Softmap_Rewind_ADDR + (savestatepos * REWIND_SLOT_SMALL);

   time_capture_val <= CAPTURE_100MS when rewind_cadence = "01" else
                       CAPTURE_500MS when rewind_cadence = "10" else
                       CAPTURE_250MS;

   time_rewind_val  <= STEP_67MS     when rewind_cadence = "01" else
                       STEP_167MS    when rewind_cadence = "10" else
                       STEP_100MS;

   -- Scale savestatecount (0..512 or 0..128) cleanly to 0..160 px bar fill with shift-add only
   count_u  <= to_unsigned(savestatecount, 10);
   count_x5 <= ("000" & count_u) + ("0" & count_u & "00");
   rewind_level <= std_logic_vector(count_x5(9 downto 2))  when rewind_large = '1' else
                   std_logic_vector(count_x5(11 downto 4));
   
   process (clk)
   begin
      if rising_edge(clk) then
      
         request_savestate <= '0';
         request_loadstate <= '0';
         rewind_load_next  <= '0';
 
         vsync_1          <= vsync;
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
         
         if (rewind_on = '0' or reset = '1' or rewind_large /= rewind_large_1 or rewind_cadence /= rewind_cadence_1) then
            rewind_enabled <= '0';
            savestatecount <= 0;
            savestatepos   <= 0;
         end if;
         
         -- Preload rewind_slow on rising edge of rewind_active so first backward step is instant
         if (rewind_active = '0') then
            rewind_slow <= 0;
         elsif (rewind_active = '1' and rewind_active_1 = '0') then
            rewind_slow <= time_rewind_val;
         elsif (rewind_slow < time_rewind_val) then
            rewind_slow <= rewind_slow + 1;
         end if;
         
         if (rewind_active = '1') then
            timer_rewind <= 0;
         elsif (timer_rewind < time_capture_val) then
            timer_rewind <= timer_rewind + 1;
         end if;
         
         if (vsync_counter < 2 and vsync = '1' and vsync_1 = '0') then
            vsync_counter <= vsync_counter + 1;
         end if;
         
         sleep_rewind <= '0';
         if (vsync_counter = 2 and rewind_active = '1') then
            sleep_rewind <= '1';
         end if;
         
         if (reset = '0' and request_busy = '0') then
            
            if (save_buffer = '1') then
               request_address   <= Softmap_SaveState_ADDR + (savestate_number * SAVESTATESIZE);
               request_is_rewind <= '0';
               request_savestate <= '1';
               save_buffer       <= '0';
            elsif (load_buffer = '1') then
               request_address   <= Softmap_SaveState_ADDR + (savestate_number * SAVESTATESIZE);
               request_is_rewind <= '0';
               request_loadstate <= '1';
               load_buffer       <= '0';
               rewind_enabled    <= '0';
               savestatecount    <= 0;
            elsif (rewind_enabled = '0' and rewind_on = '1') then
               request_address   <= Softmap_Rewind_ADDR;
               request_is_rewind <= '1';
               request_savestate <= '1';
               rewind_enabled    <= '1';
               timer_rewind      <= 0;
               savestatecount    <= 1;
               savestatepos      <= 1;
            elsif (rewind_enabled = '1' and rewind_active = '0' and timer_rewind >= time_capture_val) then
               request_address   <= rewind_slot_addr;
               request_is_rewind <= '1';
               request_savestate <= '1';
               timer_rewind      <= 0;
               if (savestatecount < max_slots) then
                  savestatecount <= savestatecount + 1;
               end if;
               if (savestatepos < (max_slots - 1)) then
                  savestatepos <= savestatepos + 1;
               else
                  savestatepos <= 0;
               end if;
            elsif (rewind_enabled = '1' and rewind_active = '1' and rewind_slow >= time_rewind_val) then
               if (savestatecount > 1) then
                  savestatecount <= savestatecount - 1;
                  if (savestatepos > 0) then
                     savestatepos <= savestatepos - 1;
                  else
                     savestatepos <= max_slots - 1;
                  end if;
                  rewind_load_next <= '1';
               end if;
               rewind_slow <= 0;
            elsif (rewind_load_next = '1') then
               request_address   <= rewind_slot_addr;
               request_is_rewind <= '1';
               request_loadstate <= '1';
               vsync_counter     <= 0;
            end if;
            
         end if;

      end if;
   end process;

end architecture;
