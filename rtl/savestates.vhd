library IEEE;
use IEEE.std_logic_1164.all;  
use IEEE.numeric_std.all;     

use work.pBus_savestates.all;

entity savestates is
   port 
   (
      clk                     : in     std_logic;  
      reset_in                : in     std_logic;
      reset_ss                : out    std_logic := '0';
      reset_delay             : out    std_logic := '0';
            
      load_done               : out    std_logic := '0';
            
      increaseSSHeaderCount   : in     std_logic;
      save                    : in     std_logic;  
      load                    : in     std_logic;
      savestate_address       : in     integer;
      savestate_busy          : out    std_logic;

      is_rewind               : in     std_logic;
      rewind_has_chr          : in     std_logic;
      rewind_chr_32k          : in     std_logic;
      rewind_full_cram        : in     std_logic;
      
      paused                  : in     std_logic;
            
      BUS_Din                 : out    std_logic_vector(BUS_buswidth-1 downto 0) := (others => '0');
      BUS_Adr                 : buffer std_logic_vector(BUS_busadr-1 downto 0) := (others => '0');
      BUS_wren                : out    std_logic := '0';
      BUS_rst                 : out    std_logic := '0';
      BUS_Dout                : in     std_logic_vector(BUS_buswidth-1 downto 0) := (others => '0');
            
      loading_savestate       : out    std_logic := '0';
      saving_savestate        : out    std_logic := '0';
      sleep_savestate         : out    std_logic := '0';
            
      Save_RAMAddr            : buffer std_logic_vector(24 downto 0) := (others => '0');
      Save_RAMRdEn            : out    std_logic := '0';
      Save_RAMWrEn            : out    std_logic := '0';
      Save_RAMWriteData       : out    std_logic_vector(7 downto 0) := (others => '0');
      Save_RAMReadData        : in     std_logic_vector(7 downto 0);
      Save_RAMType            : out    unsigned(2 downto 0);
      
      bus_out_Din             : out    std_logic_vector(63 downto 0) := (others => '0');
      bus_out_Dout            : in     std_logic_vector(63 downto 0);
      bus_out_Adr             : buffer std_logic_vector(25 downto 0) := (others => '0');
      bus_out_rnw             : out    std_logic := '0';
      bus_out_ena             : out    std_logic := '0';
      bus_out_be              : out    std_logic_vector(7 downto 0) := (others => '0');
      bus_out_done            : in     std_logic;

      dbg_save_seq            : out    std_logic_vector(7 downto 0) := (others => '0');
      dbg_save_time_bcd       : out    std_logic_vector(7 downto 0) := (others => '0');
      dbg_hdr_seq             : out    std_logic_vector(7 downto 0) := (others => '0');
      dbg_hdr_slot            : out    std_logic_vector(7 downto 0) := (others => '0');
      dbg_time_bcd            : out    std_logic_vector(7 downto 0) := (others => '0')
   );
end entity;

architecture arch of savestates is

   constant STATESIZE      : integer := 331776; -- * 4 = 1,3Mbyte (manual slot format)
   constant MAXSIZEMEM     : integer := 1048576;
   
   constant SETTLECOUNT    : integer := 100;
   constant HEADERCOUNT    : integer := 2;
   constant INTERNALSCOUNT : integer := 64; -- not all used, room for some more
   
   constant SAVETYPESCOUNT : integer := 6;
   signal savetype_counter : integer range 0 to SAVETYPESCOUNT;
   
   type save_type is record
      OFFSET     : integer range 0 to 16#FFFFFF#;
      SIZE       : integer range 0 to MAXSIZEMEM;
   end record; 
   
   type t_savetypes is array(0 to SAVETYPESCOUNT - 1) of save_type;
   constant savetypes : t_savetypes := 
   (
      (16#000000#,     256),  -- 0: OAM      -> internal BRAM
      (16#000000#,    8192),  -- 1: MAPPER   -> internal BRAM
      (16#200000#, 1048576),  -- 2: CHR      -> sdram (skipped on CHR-ROM rewind)
      (16#3A0000#,    2048),  -- 3: CHR-VRAM -> sdram
      (16#380000#,    2048),  -- 4: CPU-RAM  -> sdram
      (16#3C0000#,  262144)   -- 5: CARTRAM  -> sdram (32K on standard cart rewind)
   );

   type tstate is
   (
      IDLE,
      SAVE_WAITSETTLE,
      SAVEINTERNALS_WAIT,
      SAVEINTERNALS_WRITE,
      SAVEMEMORY_NEXT,
      SAVEMEMORY_READ,
      SAVEMEMORY_WRITE,
      SAVESIZEAMOUNT,
      LOAD_WAITSETTLE,
      LOAD_HEADERAMOUNTCHECK,
      LOADINTERNALS_READ,
      LOADINTERNALS_WRITE,
      LOADMEMORY_RESET,
      LOADMEMORY_NEXT,
      LOADMEMORY_READ,
      LOADMEMORY_WRITE
   );
   signal state : tstate := IDLE;
   
   signal count               : integer range 0 to MAXSIZEMEM := 0;
   signal maxcount            : integer range 0 to MAXSIZEMEM;
               
   signal settle              : integer range 0 to SETTLECOUNT := 0;
   
   signal bytecounter         : integer range 0 to 7 := 0;
   signal RAMAddrNext         : std_logic_vector(24 downto 0) := (others => '0');
   signal mem_step            : unsigned(2 downto 0) := (others => '0');
   
   signal header_amount       : unsigned(31 downto 0) := to_unsigned(1, 32);
   signal op_addr             : integer := 0;
   signal op_rewind           : std_logic := '0';
   signal op_has_chr          : std_logic := '0';
   signal op_chr_32k          : std_logic := '0';
   signal op_full_cram        : std_logic := '0';

   signal active_header_magic : std_logic_vector(31 downto 0);
   signal cur_region_size     : integer range 0 to MAXSIZEMEM;
   signal mem_is_bram         : std_logic;
   signal mem_limit           : unsigned(2 downto 0);
   signal mem_en_off          : unsigned(2 downto 0);
   signal rew_save_seq        : unsigned(7 downto 0) := (others => '0');
   signal dbg_save_time_bcd_r : std_logic_vector(7 downto 0) := (others => '0');
   signal op_addr_u           : unsigned(25 downto 0);

begin 

   savestate_busy    <= '0' when state = IDLE else '1';
   op_addr_u         <= to_unsigned(op_addr, 26);
   dbg_save_seq      <= std_logic_vector(rew_save_seq);
   dbg_save_time_bcd <= dbg_save_time_bcd_r;

   -- Manual savestates keep exact original STATESIZE (331776); compact rewind snapshots
   -- tag their header with "REW" + cart mutable-RAM profile bits so mismatched loads never occur.
   active_header_magic <= std_logic_vector(to_unsigned(STATESIZE, 32)) when op_rewind = '0' else
                          x"524557" & "00000" & op_full_cram & op_has_chr & op_chr_32k;

   -- Determine effective byte size for the current memory region
   process (savetype_counter, op_rewind, op_has_chr, op_chr_32k, op_full_cram)
   begin
      if (savetype_counter < SAVETYPESCOUNT) then
         cur_region_size <= savetypes(savetype_counter).SIZE;
         if (op_rewind = '1') then
            if (savetype_counter = 2) then -- CHR
               if (op_has_chr = '0') then
                  cur_region_size <= 0;     -- CHR-ROM is immutable, skip
               elsif (op_chr_32k = '1') then
                  cur_region_size <= 32768; -- Large CHR-RAM (up to 32 KiB)
               else
                  cur_region_size <= 8192;  -- Standard 8 KiB CHR-RAM
               end if;
            elsif (savetype_counter = 5) then -- CARTRAM
               if (op_full_cram = '0') then
                  cur_region_size <= 32768; -- Covers 8/16/32 KiB PRG-RAM
               else
                  cur_region_size <= 262144; -- Full 256 KiB for FDS / MMC5 / 4-screen
               end if;
            end if;
         end if;
      else
         cur_region_size <= 0;
      end if;
   end process;

   -- Fast timing: internal BRAMs (OAM/MAPPER) complete in 3 clk cycles;
   -- SDRAM ch2 (running at 4x clk85, 6 clk85/access + worst-case 6 clk85 refresh = 13 clk85)
   -- completes safely in 5 clk cycles (20 clk85 cycles: 3 high + 2 low).
   mem_is_bram <= '1' when savetype_counter <= 1 else '0';
   mem_limit   <= to_unsigned(2, 3) when mem_is_bram = '1' else to_unsigned(4, 3);
   mem_en_off  <= to_unsigned(0, 3) when mem_is_bram = '1' else to_unsigned(2, 3);

   process (clk)
   begin
      if rising_edge(clk) then
   
         bus_out_ena   <= '0';
         BUS_wren      <= '0';
         BUS_rst       <= '0';
         reset_ss      <= '0';
         reset_delay   <= '0';
         load_done     <= '0';

         bus_out_be    <= x"FF";
         
         if (mem_step < 7) then
            mem_step <= mem_step + 1;
         end if;
         if (mem_step = mem_en_off) then
            Save_RAMRdEn  <= '0';
            Save_RAMWrEn  <= '0';
         end if;
   
         case state is
         
            when IDLE =>
               savetype_counter <= 0;
               if (reset_in = '1') then
                  reset_delay <= '1';
                  reset_ss    <= '1';
                  BUS_rst     <= '1';
               elsif (save = '1') then
                  state                <= SAVE_WAITSETTLE;
                  settle               <= 0;
                  sleep_savestate      <= '1';
                  op_addr              <= savestate_address;
                  op_rewind            <= is_rewind;
                  op_has_chr           <= rewind_has_chr;
                  op_chr_32k           <= rewind_chr_32k;
                  op_full_cram         <= rewind_full_cram;
                  if (is_rewind = '0') then
                     header_amount     <= header_amount + 1;
                  end if;
               elsif (load = '1') then
                  state                <= LOAD_WAITSETTLE;
                  settle               <= 0;
                  sleep_savestate      <= '1';
                  op_addr              <= savestate_address;
                  op_rewind            <= is_rewind;
                  op_has_chr           <= rewind_has_chr;
                  op_chr_32k           <= rewind_chr_32k;
                  op_full_cram         <= rewind_full_cram;
               end if;
               
            -- #################
            -- SAVE
            -- #################
            
            when SAVE_WAITSETTLE =>
               if (paused = '0') then
                  settle <= 0;
               elsif (settle < SETTLECOUNT) then
                  settle <= settle + 1;
               else
                  state            <= SAVEINTERNALS_WAIT;
                  bus_out_Adr      <= std_logic_vector(to_unsigned(op_addr + HEADERCOUNT, 26));
                  bus_out_rnw      <= '0';
                  BUS_adr          <= (others => '0');
                  count            <= 1;
                  saving_savestate <= '1';
               end if;            
            
            when SAVEINTERNALS_WAIT =>
               bus_out_Din    <= BUS_Dout;
               bus_out_ena    <= '1';
               state          <= SAVEINTERNALS_WRITE;
            
            when SAVEINTERNALS_WRITE => 
               if (bus_out_done = '1') then
                  bus_out_Adr <= std_logic_vector(unsigned(bus_out_Adr) + 2);
                  if (count < INTERNALSCOUNT) then
                     state       <= SAVEINTERNALS_WAIT;
                     count       <= count + 1;
                     BUS_adr     <= std_logic_vector(unsigned(BUS_adr) + 1);
                  else 
                     state       <= SAVEMEMORY_NEXT;
                     count       <= 8;
                  end if;
               end if;
            
            when SAVEMEMORY_NEXT =>
               if (savetype_counter < SAVETYPESCOUNT) then
                  if (cur_region_size = 0) then
                     savetype_counter <= savetype_counter + 1;
                  else
                     state          <= SAVEMEMORY_READ;
                     bytecounter    <= 0;
                     count          <= 8;
                     maxcount       <= cur_region_size;
                     Save_RAMAddr   <= std_logic_vector(to_unsigned(savetypes(savetype_counter).OFFSET, Save_RAMAddr'length));
                     Save_RAMRdEn   <= '1';
                     mem_step       <= (others => '0');
                     Save_RAMType   <= to_unsigned(savetype_counter, 3);
                  end if;
               else
                  state          <= SAVESIZEAMOUNT;
                  bus_out_Adr    <= std_logic_vector(to_unsigned(op_addr, 26));
                  if (op_rewind = '1') then
                     bus_out_Din <= active_header_magic & std_logic_vector(rew_save_seq + 1) & std_logic_vector(op_addr_u(22 downto 15)) & dbg_save_time_bcd_r & x"A5";
                     rew_save_seq <= rew_save_seq + 1;
                  else
                     bus_out_Din <= active_header_magic & std_logic_vector(header_amount);
                  end if;
                  bus_out_ena    <= '1';
                  if (increaseSSHeaderCount = '0' and op_rewind = '0') then
                     bus_out_be  <= x"F0";
                  end if;
               end if;
            
            when SAVEMEMORY_READ =>
               if (mem_step >= mem_limit) then
                  bus_out_Din(bytecounter * 8 + 7 downto bytecounter * 8) <= Save_RAMReadData;
                  if (savetype_counter = 4) then
                     if (Save_RAMAddr(10 downto 0) = "11111111001") then
                        dbg_save_time_bcd_r(7 downto 4) <= Save_RAMReadData(3 downto 0);
                     elsif (Save_RAMAddr(10 downto 0) = "11111111010") then
                        dbg_save_time_bcd_r(3 downto 0) <= Save_RAMReadData(3 downto 0);
                     end if;
                  end if;
                  if (bytecounter < 7) then
                     bytecounter    <= bytecounter + 1;
                     Save_RAMAddr   <= std_logic_vector(unsigned(Save_RAMAddr) + 1);
                     Save_RAMRdEn   <= '1';
                     mem_step       <= (others => '0');
                  else
                     state          <= SAVEMEMORY_WRITE;
                     bus_out_ena    <= '1';
                  end if;
               end if;
               
            when SAVEMEMORY_WRITE =>
               if (bus_out_done = '1') then
                  bus_out_Adr <= std_logic_vector(unsigned(bus_out_Adr) + 2);
                  if (count < maxcount) then
                     state        <= SAVEMEMORY_READ;
                     bytecounter  <= 0;
                     count        <= count + 8;
                     Save_RAMAddr <= std_logic_vector(unsigned(Save_RAMAddr) + 1);
                     Save_RAMRdEn <= '1';
                     mem_step     <= (others => '0');
                  else 
                     savetype_counter <= savetype_counter + 1;
                     state            <= SAVEMEMORY_NEXT;
                  end if;
               end if;
            
            when SAVESIZEAMOUNT =>
               if (bus_out_done = '1') then
                  state            <= IDLE;
                  saving_savestate <= '0';
                  sleep_savestate  <= '0';
               end if;
            
            
            -- #################
            -- LOAD
            -- #################
            
            when LOAD_WAITSETTLE =>
               if (paused = '0') then
                  settle <= 0;
               elsif (settle < SETTLECOUNT) then
                  settle <= settle + 1;
               else
                  state                <= LOAD_HEADERAMOUNTCHECK;
                  bus_out_Adr          <= std_logic_vector(to_unsigned(op_addr, 26));
                  bus_out_rnw          <= '1';
                  bus_out_ena          <= '1';
               end if;
               
            when LOAD_HEADERAMOUNTCHECK =>
               if (bus_out_done = '1') then
                  if (bus_out_Dout(63 downto 32) = active_header_magic) then
                     if (op_rewind = '0') then
                        header_amount     <= unsigned(bus_out_Dout(31 downto 0));
                     else
                        dbg_hdr_seq       <= bus_out_Dout(31 downto 24);
                        dbg_hdr_slot      <= bus_out_Dout(23 downto 16);
                     end if;
                     state                <= LOADINTERNALS_READ;
                     bus_out_Adr          <= std_logic_vector(to_unsigned(op_addr + HEADERCOUNT, 26));
                     bus_out_ena          <= '1';
                     BUS_adr              <= (others => '0');
                     count                <= 1;
                     loading_savestate    <= '1';
                  else
                     dbg_hdr_seq          <= x"FF";
                     dbg_hdr_slot         <= x"FF";
                     state                <= IDLE;
                     sleep_savestate      <= '0';
                  end if;
               end if;
            
            when LOADINTERNALS_READ =>
               if (bus_out_done = '1') then
                  state           <= LOADINTERNALS_WRITE;
                  BUS_Din         <= bus_out_Dout;
                  BUS_wren        <= '1';
               end if;
            
            when LOADINTERNALS_WRITE => 
               bus_out_Adr <= std_logic_vector(unsigned(bus_out_Adr) + 2);
               if (count < INTERNALSCOUNT) then
                  state          <= LOADINTERNALS_READ;
                  count          <= count + 1;
                  bus_out_ena    <= '1';
                  BUS_adr        <= std_logic_vector(unsigned(BUS_adr) + 1);
               else 
                  state          <= LOADMEMORY_RESET;
               end if;

            when LOADMEMORY_RESET =>
               reset_ss  <= '1';
               state     <= LOADMEMORY_NEXT;
               count     <= 8;
               mem_step  <= (others => '1');
            
            when LOADMEMORY_NEXT =>
               if (mem_step >= mem_limit) then
                  if (savetype_counter < SAVETYPESCOUNT) then
                     if (cur_region_size = 0) then
                        savetype_counter <= savetype_counter + 1;
                     else
                        state          <= LOADMEMORY_READ;
                        count          <= 8;
                        maxcount       <= cur_region_size;
                        RAMAddrNext    <= std_logic_vector(to_unsigned(savetypes(savetype_counter).OFFSET, Save_RAMAddr'length));
                        bytecounter    <= 0;
                        bus_out_ena    <= '1';
                        Save_RAMType   <= to_unsigned(savetype_counter, 3);
                     end if;
                  else
                     state             <= IDLE;
                     loading_savestate <= '0';
                     sleep_savestate   <= '0';
                     load_done         <= '1';
                  end if;
               end if;
            
            when LOADMEMORY_READ =>
               if (bus_out_done = '1') then
                  state             <= LOADMEMORY_WRITE;
               end if;
               
            when LOADMEMORY_WRITE =>
               if (mem_step >= mem_limit) then
                  RAMAddrNext                    <= std_logic_vector(unsigned(RAMAddrNext) + 1);
                  Save_RAMAddr                   <= RAMAddrNext;
                  Save_RAMWrEn                   <= '1';
                  Save_RAMWriteData              <= bus_out_Dout(bytecounter * 8 + 7 downto bytecounter * 8);
                  if (savetype_counter = 4) then
                     if (RAMAddrNext(10 downto 0) = "11111111001") then
                        dbg_time_bcd(7 downto 4) <= bus_out_Dout(bytecounter * 8 + 3 downto bytecounter * 8);
                     elsif (RAMAddrNext(10 downto 0) = "11111111010") then
                        dbg_time_bcd(3 downto 0) <= bus_out_Dout(bytecounter * 8 + 3 downto bytecounter * 8);
                     end if;
                  end if;
                  mem_step                       <= (others => '0');
                  if (bytecounter < 7) then
                     bytecounter       <= bytecounter + 1;
                  else
                     bus_out_Adr  <= std_logic_vector(unsigned(bus_out_Adr) + 2);
                     if (count < maxcount) then
                        state          <= LOADMEMORY_READ;
                        count          <= count + 8;
                        bytecounter    <= 0;
                        bus_out_ena    <= '1';
                     else 
                        savetype_counter <= savetype_counter + 1;
                        state            <= LOADMEMORY_NEXT;
                     end if;
                  end if;
               end if;
         
         end case;
         
      end if;
   end process;
   

end architecture;
