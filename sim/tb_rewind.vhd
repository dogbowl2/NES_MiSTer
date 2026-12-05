--------------------------------------------------------------------------------
-- tb_rewind.vhd — Automated Self-Checking GHDL Testbench (Milestone 5)
-- Tests: rtl/bus_savestates.vhd, rtl/savestates.vhd, rtl/statemanager.vhd
--
-- Verifies:
--   1. Manual Savestate Slot 0 (.ss format, STATESIZE header, full MAPPER BRAM)
--   2. Compact Rewind capture/load (REW header, Region 1 MAPPER skipped)
--   3. Build #8 regression guard: REW_RENDER_ONE must NOT pause on early-VBlank
--      before frame_top (scanline 0) has occurred
--   4. Multi-slot reverse stepping, rewind_level bar scaling, resume & 2nd rewind
--   5. Full-CARTRAM fallback (rewind_full_cram=1 preserves MAPPER + 256K CARTRAM)
--------------------------------------------------------------------------------

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pBus_savestates.all;

entity tb_rewind is
end entity;

architecture sim of tb_rewind is

   constant CLK_PERIOD : time := 46 ns; -- ~21.477 MHz

   -- Compact testbench DDR3 map (DWORD addresses)
   constant TB_MANUAL_ADDR : integer := 0;
   constant TB_REWIND_ADDR : integer := 16#100000#; -- 1M DWORDs

   -- Small behavioral DDR3 backing stores (64-bit QWORD arrays)
   -- Manual slot 0 needs 331776 DWORDs / 2 = 165888 QWORDs (+1 header)
   type t_manual_ddr is array (0 to 166000) of std_logic_vector(63 downto 0);
   -- 8 rewind slots x 16384 QWORDs (128 KiB each) = 131072 QWORDs (or 2 x 512 KiB)
   type t_rewind_ddr is array (0 to 131072) of std_logic_vector(63 downto 0);

   signal clk                   : std_logic := '0';
   signal sim_done              : std_logic := '0';

   signal reset                 : std_logic := '1';
   signal reset_ss              : std_logic;
   signal reset_delay           : std_logic;
   signal load_done             : std_logic;

   signal rewind_on             : std_logic := '0';
   signal rewind_active         : std_logic := '0';
   signal rewind_cadence        : std_logic_vector(1 downto 0) := "01"; -- 100ms (fastest)
   signal rewind_has_chr        : std_logic := '0';
   signal rewind_chr_32k        : std_logic := '0';
   signal rewind_full_cram      : std_logic := '0';

   signal savestate_number      : integer := 0;
   signal save_btn              : std_logic := '0';
   signal load_btn              : std_logic := '0';

   signal sleep_rewind          : std_logic;
   signal sleep_savestates      : std_logic;
   signal sleep_total           : std_logic;
   signal corepaused            : std_logic := '0';
   signal frame_top             : std_logic := '0';
   signal vblank                : std_logic := '0';

   signal req_save              : std_logic;
   signal req_load              : std_logic;
   signal req_is_rewind         : std_logic;
   signal req_address           : integer;
   signal savestate_busy        : std_logic;
   signal rewind_level          : std_logic_vector(7 downto 0);

   signal BUS_Din               : std_logic_vector(63 downto 0);
   signal BUS_Adr               : std_logic_vector(9 downto 0);
   signal BUS_wren              : std_logic;
   signal BUS_rst               : std_logic;
   signal BUS_Dout              : std_logic_vector(63 downto 0);

   signal reg0_live             : std_logic_vector(63 downto 0) := (others => '0');
   signal reg0_ss_out           : std_logic_vector(63 downto 0);

   signal loading_savestate     : std_logic;
   signal saving_savestate      : std_logic;

   signal Save_RAMAddr          : std_logic_vector(24 downto 0);
   signal Save_RAMRdEn          : std_logic;
   signal Save_RAMWrEn          : std_logic;
   signal Save_RAMWriteData     : std_logic_vector(7 downto 0);
   signal Save_RAMReadData      : std_logic_vector(7 downto 0) := (others => '0');
   signal Save_RAMType          : unsigned(2 downto 0);

   signal bus_out_Din           : std_logic_vector(63 downto 0);
   signal bus_out_Dout          : std_logic_vector(63 downto 0) := (others => '0');
   signal bus_out_Adr           : std_logic_vector(25 downto 0);
   signal bus_out_rnw           : std_logic;
   signal bus_out_ena           : std_logic;
   signal bus_out_be            : std_logic_vector(7 downto 0);
   signal bus_out_done          : std_logic := '0';

   -- Behavioral NES RAMs (sampled addresses tested for integrity)
   type t_byte_arr is array (natural range <>) of std_logic_vector(7 downto 0);
   signal oam_ram               : t_byte_arr(0 to 255)  := (others => x"00");
   signal map_ram               : t_byte_arr(0 to 8191) := (others => x"00");
   signal cpu_ram               : t_byte_arr(0 to 2047) := (others => x"00");
   signal vram_ram              : t_byte_arr(0 to 2047) := (others => x"00");
   signal chr_ram_lo            : t_byte_arr(0 to 8191) := (others => x"00");
   signal cram_lo               : t_byte_arr(0 to 1023) := (others => x"00");

   signal map_ram_accessed      : std_logic := '0';
   signal clear_map_flag        : std_logic := '0';

   -- Testbench RAM mutation interface (avoids multi-driver on RAM signals)
   signal tb_ram_wr             : std_logic := '0';
   signal tb_ram_tag            : std_logic_vector(7 downto 0) := (others => '0');

   -- Observe last written header at slot 0 of manual or rewind
   signal last_manual_hdr       : std_logic_vector(63 downto 0) := (others => '0');
   signal last_rewind_hdr       : std_logic_vector(63 downto 0) := (others => '0');

begin

   clk <= not clk after CLK_PERIOD / 2 when sim_done = '0' else '0';

   sleep_total <= sleep_rewind or sleep_savestates;

   -- Mock core pause synchronization (2-cycle response to sleep_total)
   process (clk)
      variable pause_d : std_logic := '0';
   begin
      if rising_edge(clk) then
         if reset = '1' then
            pause_d    := '0';
            corepaused <= '0';
         else
            corepaused <= pause_d;
            pause_d    := sleep_total;
         end if;
      end if;
   end process;

   -- Internal savestate register #0
   i_reg0 : entity work.eReg_SavestateV
      generic map (
         Adr => 0,
         def => x"0000000000000000"
      )
      port map (
         clk      => clk,
         BUS_Din  => BUS_Din,
         BUS_Adr  => BUS_Adr,
         BUS_wren => BUS_wren,
         BUS_rst  => BUS_rst,
         BUS_Dout => BUS_Dout,
         Din      => reg0_live,
         Dout     => reg0_ss_out
      );

   -- DUT: statemanager
   dut_sm : entity work.statemanager
      generic map (
         Softmap_SaveState_ADDR => TB_MANUAL_ADDR,
         Softmap_Rewind_ADDR    => TB_REWIND_ADDR
      )
      port map (
         clk               => clk,
         reset             => reset,

         rewind_on         => rewind_on,
         rewind_active     => rewind_active,
         rewind_cadence    => rewind_cadence,
         rewind_large      => rewind_full_cram,

         savestate_number  => savestate_number,
         save              => save_btn,
         load              => load_btn,

         sleep_rewind      => sleep_rewind,
         frame_top         => frame_top,
         vblank            => vblank,
         corepaused        => corepaused,

         request_savestate => req_save,
         request_loadstate => req_load,
         request_is_rewind => req_is_rewind,
         request_address   => req_address,
         request_busy      => savestate_busy,

         rewind_level      => rewind_level
      );

   -- DUT: savestates
   dut_ss : entity work.savestates
      port map (
         clk                   => clk,
         reset_in              => reset,
         reset_ss              => reset_ss,
         reset_delay           => reset_delay,

         load_done             => load_done,

         increaseSSHeaderCount => '1',
         save                  => req_save,
         load                  => req_load,
         savestate_address     => req_address,
         savestate_busy        => savestate_busy,

         is_rewind             => req_is_rewind,
         rewind_has_chr        => rewind_has_chr,
         rewind_chr_32k        => rewind_chr_32k,
         rewind_full_cram      => rewind_full_cram,

         paused                => corepaused,

         BUS_Din               => BUS_Din,
         BUS_Adr               => BUS_Adr,
         BUS_wren              => BUS_wren,
         BUS_rst               => BUS_rst,
         BUS_Dout              => BUS_Dout,

         loading_savestate     => loading_savestate,
         saving_savestate      => saving_savestate,
         sleep_savestate       => sleep_savestates,

         Save_RAMAddr          => Save_RAMAddr,
         Save_RAMRdEn          => Save_RAMRdEn,
         Save_RAMWrEn          => Save_RAMWrEn,
         Save_RAMWriteData     => Save_RAMWriteData,
         Save_RAMReadData      => Save_RAMReadData,
         Save_RAMType          => Save_RAMType,

         bus_out_Din           => bus_out_Din,
         bus_out_Dout          => bus_out_Dout,
         bus_out_Adr           => bus_out_Adr,
         bus_out_rnw           => bus_out_rnw,
         bus_out_ena           => bus_out_ena,
         bus_out_be            => bus_out_be,
         bus_out_done          => bus_out_done
      );

   -- Behavioral SDRAM + OAM + MAPPER BRAM model
   process (clk)
      variable idx : integer;
   begin
      if rising_edge(clk) then
         if clear_map_flag = '1' then
            map_ram_accessed <= '0';
         end if;

         if tb_ram_wr = '1' then
            oam_ram(0)     <= tb_ram_tag;
            oam_ram(255)   <= not tb_ram_tag;
            map_ram(0)     <= std_logic_vector(unsigned(tb_ram_tag) + 1);
            chr_ram_lo(0)  <= std_logic_vector(unsigned(tb_ram_tag) + 2);
            vram_ram(0)    <= std_logic_vector(unsigned(tb_ram_tag) + 3);
            cpu_ram(0)     <= std_logic_vector(unsigned(tb_ram_tag) + 4);
            cram_lo(0)     <= std_logic_vector(unsigned(tb_ram_tag) + 5);
         end if;

         if Save_RAMRdEn = '1' then
            case to_integer(Save_RAMType) is
               when 0 =>
                  Save_RAMReadData <= oam_ram(to_integer(unsigned(Save_RAMAddr(7 downto 0))));
               when 1 =>
                  map_ram_accessed <= '1';
                  Save_RAMReadData <= map_ram(to_integer(unsigned(Save_RAMAddr(12 downto 0))));
               when 2 =>
                  idx := to_integer(unsigned(Save_RAMAddr(19 downto 0)));
                  if idx < 8192 then
                     Save_RAMReadData <= chr_ram_lo(idx);
                  else
                     Save_RAMReadData <= x"CC";
                  end if;
               when 3 =>
                  Save_RAMReadData <= vram_ram(to_integer(unsigned(Save_RAMAddr(10 downto 0))));
               when 4 =>
                  Save_RAMReadData <= cpu_ram(to_integer(unsigned(Save_RAMAddr(10 downto 0))));
               when 5 =>
                  idx := to_integer(unsigned(Save_RAMAddr(17 downto 0)));
                  if idx < 1024 then
                     Save_RAMReadData <= cram_lo(idx);
                  else
                     Save_RAMReadData <= x"55";
                  end if;
               when others =>
                  Save_RAMReadData <= x"00";
            end case;
         end if;

         if Save_RAMWrEn = '1' then
            case to_integer(Save_RAMType) is
               when 0 =>
                  oam_ram(to_integer(unsigned(Save_RAMAddr(7 downto 0)))) <= Save_RAMWriteData;
               when 1 =>
                  map_ram_accessed <= '1';
                  map_ram(to_integer(unsigned(Save_RAMAddr(12 downto 0)))) <= Save_RAMWriteData;
               when 2 =>
                  idx := to_integer(unsigned(Save_RAMAddr(19 downto 0)));
                  if idx < 8192 then
                     chr_ram_lo(idx) <= Save_RAMWriteData;
                  end if;
               when 3 =>
                  vram_ram(to_integer(unsigned(Save_RAMAddr(10 downto 0)))) <= Save_RAMWriteData;
               when 4 =>
                  cpu_ram(to_integer(unsigned(Save_RAMAddr(10 downto 0)))) <= Save_RAMWriteData;
               when 5 =>
                  idx := to_integer(unsigned(Save_RAMAddr(17 downto 0)));
                  if idx < 1024 then
                     cram_lo(idx) <= Save_RAMWriteData;
                  end if;
               when others =>
                  null;
            end case;
         end if;
      end if;
   end process;

   -- Behavioral DDR3 model (single-cycle acknowledge, full byte-enable support)
   process (clk)
      variable manual_ddr : t_manual_ddr := (others => (others => '0'));
      variable rewind_ddr : t_rewind_ddr := (others => (others => '0'));
      variable dw_addr    : integer;
      variable qw_idx     : integer;
      variable word_val   : std_logic_vector(63 downto 0);
   begin
      if rising_edge(clk) then
         bus_out_done <= '0';
         if bus_out_ena = '1' then
            dw_addr := to_integer(unsigned(bus_out_Adr));
            bus_out_done <= '1';
            if dw_addr < TB_REWIND_ADDR then
               qw_idx := dw_addr / 2;
               if qw_idx <= manual_ddr'high then
                  if bus_out_rnw = '1' then
                     bus_out_Dout <= manual_ddr(qw_idx);
                  else
                     word_val := manual_ddr(qw_idx);
                     for b in 0 to 7 loop
                        if bus_out_be(b) = '1' then
                           word_val(b*8+7 downto b*8) := bus_out_Din(b*8+7 downto b*8);
                        end if;
                     end loop;
                     manual_ddr(qw_idx) := word_val;
                     if qw_idx = 0 then
                        last_manual_hdr <= word_val;
                     end if;
                  end if;
               end if;
            else
               qw_idx := ((dw_addr - TB_REWIND_ADDR) / 2) mod 131072;
               if bus_out_rnw = '1' then
                  bus_out_Dout <= rewind_ddr(qw_idx);
               else
                  word_val := rewind_ddr(qw_idx);
                  for b in 0 to 7 loop
                     if bus_out_be(b) = '1' then
                        word_val(b*8+7 downto b*8) := bus_out_Din(b*8+7 downto b*8);
                     end if;
                  end loop;
                  rewind_ddr(qw_idx) := word_val;
                  if (dw_addr - TB_REWIND_ADDR) = 0 then
                     last_rewind_hdr <= word_val;
                  end if;
               end if;
            end if;
         end if;
      end if;
   end process;

   -- Main test sequencer
   process
      procedure tick(n : integer := 1) is
      begin
         for i in 1 to n loop
            wait until rising_edge(clk);
         end loop;
      end procedure;

      procedure set_ram_state(tag : std_logic_vector(7 downto 0); reg_val : std_logic_vector(63 downto 0)) is
      begin
         reg0_live  <= reg_val;
         tb_ram_tag <= tag;
         tb_ram_wr  <= '1';
         tick(1);
         tb_ram_wr  <= '0';
         tick(1);
      end procedure;

      procedure wait_busy_cycle is
         variable guard : integer := 0;
      begin
         while savestate_busy = '0' loop
            tick(1);
            guard := guard + 1;
            assert guard < 3000000 report "Timeout waiting for savestate_busy=1" severity failure;
         end loop;
         guard := 0;
         while savestate_busy = '1' loop
            tick(1);
            guard := guard + 1;
            assert guard < 15000000 report "Timeout waiting for savestate_busy=0" severity failure;
         end loop;
         tick(5);
      end procedure;

   begin
      report "=== [tb_rewind] Starting Milestone 5 GHDL Rewind Testbench ===";

      -- Release reset
      reset <= '1';
      tick(10);
      reset <= '0';
      tick(10);

      --------------------------------------------------------------------------
      -- TEST 1: Manual Savestate Slot 0 Save & Load (.ss compatibility)
      --------------------------------------------------------------------------
      report "[TEST 1] Manual Savestate Slot 0 save & load...";
      clear_map_flag <= '1'; tick(1); clear_map_flag <= '0';
      set_ram_state(x"A0", x"1122334455667788");

      save_btn <= '1'; tick(2); save_btn <= '0';
      wait_busy_cycle;

      assert last_manual_hdr(63 downto 32) = std_logic_vector(to_unsigned(331776, 32))
         report "TEST 1 FAIL: Manual header magic mismatch!" severity failure;
      assert map_ram_accessed = '1'
         report "TEST 1 FAIL: Manual save did not read MAPPER BRAM!" severity failure;

      -- Overwrite live state with garbage, then load Slot 0
      set_ram_state(x"00", x"0000000000000000");
      load_btn <= '1'; tick(2); load_btn <= '0';
      wait_busy_cycle;

      assert reg0_ss_out = x"1122334455667788"
         report "TEST 1 FAIL: Manual load internal reg0 mismatch!" severity failure;
      assert oam_ram(0) = x"A0" and map_ram(0) = x"A1" and chr_ram_lo(0) = x"A2"
         and vram_ram(0) = x"A3" and cpu_ram(0) = x"A4" and cram_lo(0) = x"A5"
         report "TEST 1 FAIL: Manual load RAM restoration mismatch!" severity failure;
      report "[TEST 1] PASS";

      --------------------------------------------------------------------------
      -- TEST 2: Compact Rewind Capture (CHR-ROM, rewind_full_cram=0)
      -- Verifies Region 1 MAPPER is skipped and 3 snapshots capture cleanly
      --------------------------------------------------------------------------
      report "[TEST 2] Compact Rewind capture (3 slots, CHR-ROM, MAPPER skipped)...";
      rewind_has_chr   <= '0';
      rewind_chr_32k   <= '0';
      rewind_full_cram <= '0';
      rewind_cadence   <= "01"; -- 100 ms
      clear_map_flag   <= '1'; tick(1); clear_map_flag <= '0';

      -- Slot 0 (captured immediately when rewind_on goes 1)
      set_ram_state(x"10", x"0000000000000010");
      rewind_on <= '1';
      wait_busy_cycle;

      assert last_rewind_hdr(63 downto 32) = x"52455700"
         report "TEST 2 FAIL: Rewind CHR-ROM header magic mismatch!" severity failure;
      assert map_ram_accessed = '0'
         report "TEST 2 FAIL: Compact rewind should skip Region 1 MAPPER BRAM!" severity failure;

      -- Slot 1 (captured after 100ms timer)
      set_ram_state(x"20", x"0000000000000020");
      wait_busy_cycle;

      -- Slot 2 (captured after another 100ms timer)
      set_ram_state(x"30", x"0000000000000030");
      wait_busy_cycle;
      assert map_ram_accessed = '0'
         report "TEST 2 FAIL: MAPPER BRAM accessed during compact rewind!" severity failure;
      -- True ring-buffer fill bar: 3 of 512 slots should show 1-px sliver (0x01), NOT 100% (0xA0)
      assert rewind_level = x"01"
         report "TEST 2 FAIL: True buffer bar should show 0x01 for 3/512 slots!" severity failure;
      report "[TEST 2] PASS";

      --------------------------------------------------------------------------
      -- TEST 3: Build #8 Regression Guard — Early-VBlank frame_top Gate
      -- + TEST 4: Multi-slot Reverse Stepping & Bar Scaling
      --------------------------------------------------------------------------
      report "[TEST 3 & 4] Rewind stepping + Build #8 early-VBlank frame_top guard...";
      -- Mutate live RAM before holding rewind
      set_ram_state(x"FF", x"FFFFFFFFFFFFFFFF");

      -- Hold rewind button -> should load Slot 1 (since savestatepos pointed at next slot 3,
      -- wait: count=3, pos=3 -> decrements to count=2, pos=2! Wait: pos=2 holds Slot 2!)
      -- Actually let's check:
      --   Slot 0 saved at pos=0 -> count=1, pos=1
      --   Slot 1 saved at pos=1 -> count=2, pos=2
      --   Slot 2 saved at pos=2 -> count=3, pos=3
      --   Rewind press: count 3->2, pos 3->2 -> loads Slot 2 (tag 0x30)!
      rewind_active <= '1';
      wait_busy_cycle; -- loads Slot 2

      assert reg0_ss_out = x"0000000000000030" and cpu_ram(0) = x"34" and oam_ram(0) = x"30"
         report "TEST 4 FAIL: First rewind step did not restore Slot 2 (0x30)!" severity failure;
      assert map_ram_accessed = '0'
         report "TEST 4 FAIL: Compact rewind load accessed MAPPER BRAM!" severity failure;

      -- Wait for core to unpause into REW_RENDER_ONE
      tick(20);
      assert corepaused = '0' and sleep_rewind = '0'
         report "TEST 3 FAIL: Core did not unpause into REW_RENDER_ONE!" severity failure;

      -- BUILD #8 REGRESSION CHECK:
      -- Pulse vblank 0->1 WITHOUT frame_top='1' first (simulating scanline 241 cycle 20 -> 269).
      -- statemanager MUST IGNORE this false early-VBlank and keep sleep_rewind='0'!
      vblank <= '0'; frame_top <= '0'; tick(5);
      vblank <= '1'; tick(10);
      assert sleep_rewind = '0'
         report "TEST 3 FAIL: REW_RENDER_ONE false-triggered on early VBlank without frame_top!" severity failure;
      vblank <= '0'; tick(5);

      -- Now simulate real frame: scanline 0 (frame_top='1'), active scanlines, then vblank 0->1
      frame_top <= '1'; tick(4); frame_top <= '0'; tick(10);
      vblank    <= '1'; tick(4);
      assert sleep_rewind = '1'
         report "TEST 3 FAIL: REW_RENDER_ONE did not pause after frame_top + vblank rise!" severity failure;
      vblank    <= '0';

      -- Keep holding rewind_active -> after HOLD_100MS, should automatically load Slot 1 (0x20)!
      wait_busy_cycle;
      assert reg0_ss_out = x"0000000000000020" and cpu_ram(0) = x"24" and oam_ram(0) = x"20"
         report "TEST 4 FAIL: Second rewind step did not restore Slot 1 (0x20)!" severity failure;

      -- Complete 1 frame render for Slot 1
      tick(20);
      frame_top <= '1'; tick(4); frame_top <= '0'; tick(10);
      vblank    <= '1'; tick(4);
      assert sleep_rewind = '1'
         report "TEST 4 FAIL: Did not hold after Slot 1 render!" severity failure;
      vblank    <= '0';

      -- Check rewind_level dropped to 0x00 at count=1 (wait 20 cycles for 8-cycle divider)
      tick(20);
      assert rewind_level = x"00"
         report "TEST 4 FAIL: rewind_level did not reach 0x00 at oldest slot!" severity failure;

      -- Release rewind and verify clean return to live play
      rewind_active <= '0';
      tick(20);
      assert sleep_rewind = '0' and corepaused = '0'
         report "TEST 4 FAIL: Did not resume cleanly after releasing rewind!" severity failure;
      report "[TEST 3 & 4] PASS";

      --------------------------------------------------------------------------
      -- TEST 5: Full-CARTRAM Fallback (rewind_full_cram=1, e.g. FDS / MMC5)
      --------------------------------------------------------------------------
      report "[TEST 5] Full-CARTRAM fallback (rewind_full_cram=1)...";
      clear_map_flag   <= '1'; tick(1); clear_map_flag <= '0';
      set_ram_state(x"70", x"0000000000000070");
      -- Toggling rewind_full_cram resets ring buffer and captures Slot 0 immediately
      rewind_full_cram <= '1';
      wait_busy_cycle;

      assert last_rewind_hdr(63 downto 32) = x"52455704"
         report "TEST 5 FAIL: Full-CARTRAM header magic mismatch (expected 0x52455704)!" severity failure;
      assert map_ram_accessed = '1'
         report "TEST 5 FAIL: Full-CARTRAM rewind did not save MAPPER BRAM!" severity failure;
      report "[TEST 5] PASS";

      report "=== [tb_rewind] ALL 5 TESTS PASSED! ===";
      sim_done <= '1';
      wait;
   end process;

end architecture;
