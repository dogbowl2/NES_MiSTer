// =============================================================================
// rewind_hud.sv — Bottom-Center NSO-Style Rewind HUD Overlay (0 M10K, 0 DSP)
// =============================================================================
// Renders a translucent rounded pill overlay in the bottom-center 216p-safe
// region of the 256x240 active NES frame (visible ONLY while rewind_active=1):
//
//   scanlines 208..223 (16 px tall), cycles 36..219 (184 px wide):
//     [  <<  |========128px cyan bar========|  0:51  ]
//
//   - Translucent dark-navy pill backdrop with 1-px rounded corners
//   - Left 9x7 '<<' rewind glyph (bright cyan when buffered, dim at 0:00)
//   - Center 128-px cyan fill bar + white playhead cap + 25/50/75% ticks
//   - Right live M:SS buffered-time readout (4x5 pixel bitmap font)
// =============================================================================

module rewind_hud (
	input        rewind_active,
	input  [8:0] scanline,
	input  [8:0] cycle,
	input  [7:0] rewind_level,  // 0..128 px filled width
	input  [6:0] rewind_secs,   // 0..64 seconds remaining in buffer
	input  [7:0] vid_r,
	input  [7:0] vid_g,
	input  [7:0] vid_b,
	output [7:0] out_r,
	output [7:0] out_g,
	output [7:0] out_b
);

	// Pill bounding box: cycles 36..219 (184 px), scanlines 208..222 (15 px, exact center ly=7)
	wire in_rect = rewind_active &&
	               (scanline >= 9'd208) && (scanline <= 9'd222) &&
	               (cycle    >= 9'd36)  && (cycle    <= 9'd219);

	wire [8:0] lx_full = cycle    - 9'd36;
	wire [8:0] ly_full = scanline - 9'd208;
	wire [7:0] lx      = lx_full[7:0]; // 0..183
	wire [3:0] ly      = ly_full[3:0]; // 0..14

	wire is_corner = ((lx == 8'd0) || (lx == 8'd183)) && ((ly == 4'd0) || (ly == 4'd14));
	wire in_pill   = in_rect && !is_corner;

	wire is_border = in_pill && (
		(ly == 4'd0) || (ly == 4'd14) ||
		(lx == 8'd0) || (lx == 8'd183) ||
		(((lx == 8'd1) || (lx == 8'd182)) && ((ly == 4'd1) || (ly == 4'd13)))
	);

	// -------------------------------------------------------------------------
	// 1. Left '<<' Rewind Glyph (two 4x7 triangles at lx=8..11 & lx=13..16, ly=4..10)
	// -------------------------------------------------------------------------
	wire       in_glyph_y = (ly >= 4'd4) && (ly <= 4'd10);
	wire [3:0] gy_full    = ly - 4'd4;
	wire [2:0] gy         = gy_full[2:0]; // 0..6
	wire [2:0] g_dy       = (gy >= 3'd3) ? (gy - 3'd3) : (3'd3 - gy); // 0..3

	wire       in_tri1    = in_glyph_y && (lx >= 8'd8)  && (lx <= 8'd11);
	wire       in_tri2    = in_glyph_y && (lx >= 8'd13) && (lx <= 8'd16);
	wire [7:0] tri1_full  = lx - 8'd8;
	wire [7:0] tri2_full  = lx - 8'd13;
	wire [2:0] tri1_x     = tri1_full[2:0];
	wire [2:0] tri2_x     = tri2_full[2:0];
	wire       glyph_px   = in_pill && ((in_tri1 && (tri1_x >= g_dy)) || (in_tri2 && (tri2_x >= g_dy)));
	wire       has_buf    = (rewind_level != 8'd0);

	// -------------------------------------------------------------------------
	// 2. Center 128-px Progress Bar (frame lx=23..152, ly=4..10; fill bx=0..127, ly=5..9)
	// -------------------------------------------------------------------------
	wire       in_bar_box    = in_pill && (lx >= 8'd23) && (lx <= 8'd152) && (ly >= 4'd4) && (ly <= 4'd10);
	wire       bar_frame     = in_bar_box && ((lx == 8'd23) || (lx == 8'd152) || (ly == 4'd4) || (ly == 4'd10));
	wire       in_bar_inner  = in_bar_box && !bar_frame;
	wire [7:0] bx            = lx - 8'd24; // 0..127

	wire       bar_filled    = in_bar_inner && (bx < rewind_level);
	wire       bar_hi_row    = bar_filled && (ly == 4'd5);
	wire       bar_head      = in_bar_inner && has_buf &&
	                           ({1'b0, bx} + 9'd2 >= {1'b0, rewind_level}) &&
	                           ({1'b0, bx} < {1'b0, rewind_level});
	wire       bar_tick      = in_bar_inner && !bar_filled && (ly >= 4'd8) &&
	                           ((bx == 8'd32) || (bx == 8'd64) || (bx == 8'd96));

	// -------------------------------------------------------------------------
	// 3. Right Live M:SS Readout (lx=159..174, ly=5..9, 4x5 bitmap font)
	// -------------------------------------------------------------------------
	wire       over_60  = (rewind_secs >= 7'd60);
	wire [6:0] rem_sec  = over_60 ? (rewind_secs - 7'd60) : rewind_secs;
	wire [3:0] dig_min  = over_60 ? 4'd1 : 4'd0;

	reg  [3:0] dig_tens;
	reg  [3:0] dig_ones;
	reg  [6:0] ones_tmp;
	always @* begin
		if (rem_sec >= 7'd50) begin
			dig_tens = 4'd5;
			ones_tmp = rem_sec - 7'd50;
		end else if (rem_sec >= 7'd40) begin
			dig_tens = 4'd4;
			ones_tmp = rem_sec - 7'd40;
		end else if (rem_sec >= 7'd30) begin
			dig_tens = 4'd3;
			ones_tmp = rem_sec - 7'd30;
		end else if (rem_sec >= 7'd20) begin
			dig_tens = 4'd2;
			ones_tmp = rem_sec - 7'd20;
		end else if (rem_sec >= 7'd10) begin
			dig_tens = 4'd1;
			ones_tmp = rem_sec - 7'd10;
		end else begin
			dig_tens = 4'd0;
			ones_tmp = rem_sec;
		end
		dig_ones = ones_tmp[3:0];
	end

	function automatic [3:0] font_row(input [3:0] digit, input [2:0] row);
		case ({digit, row})
			// 0
			{4'd0, 3'd0}: font_row = 4'b0110;
			{4'd0, 3'd1}: font_row = 4'b1001;
			{4'd0, 3'd2}: font_row = 4'b1001;
			{4'd0, 3'd3}: font_row = 4'b1001;
			{4'd0, 3'd4}: font_row = 4'b0110;
			// 1
			{4'd1, 3'd0}: font_row = 4'b0010;
			{4'd1, 3'd1}: font_row = 4'b0110;
			{4'd1, 3'd2}: font_row = 4'b0010;
			{4'd1, 3'd3}: font_row = 4'b0010;
			{4'd1, 3'd4}: font_row = 4'b0111;
			// 2
			{4'd2, 3'd0}: font_row = 4'b0110;
			{4'd2, 3'd1}: font_row = 4'b1001;
			{4'd2, 3'd2}: font_row = 4'b0010;
			{4'd2, 3'd3}: font_row = 4'b0100;
			{4'd2, 3'd4}: font_row = 4'b1111;
			// 3
			{4'd3, 3'd0}: font_row = 4'b1110;
			{4'd3, 3'd1}: font_row = 4'b0001;
			{4'd3, 3'd2}: font_row = 4'b0110;
			{4'd3, 3'd3}: font_row = 4'b0001;
			{4'd3, 3'd4}: font_row = 4'b1110;
			// 4
			{4'd4, 3'd0}: font_row = 4'b1001;
			{4'd4, 3'd1}: font_row = 4'b1001;
			{4'd4, 3'd2}: font_row = 4'b1111;
			{4'd4, 3'd3}: font_row = 4'b0001;
			{4'd4, 3'd4}: font_row = 4'b0001;
			// 5
			{4'd5, 3'd0}: font_row = 4'b1111;
			{4'd5, 3'd1}: font_row = 4'b1000;
			{4'd5, 3'd2}: font_row = 4'b1110;
			{4'd5, 3'd3}: font_row = 4'b0001;
			{4'd5, 3'd4}: font_row = 4'b1110;
			// 6
			{4'd6, 3'd0}: font_row = 4'b0111;
			{4'd6, 3'd1}: font_row = 4'b1000;
			{4'd6, 3'd2}: font_row = 4'b1110;
			{4'd6, 3'd3}: font_row = 4'b1001;
			{4'd6, 3'd4}: font_row = 4'b0110;
			// 7
			{4'd7, 3'd0}: font_row = 4'b1111;
			{4'd7, 3'd1}: font_row = 4'b0001;
			{4'd7, 3'd2}: font_row = 4'b0010;
			{4'd7, 3'd3}: font_row = 4'b0100;
			{4'd7, 3'd4}: font_row = 4'b0100;
			// 8
			{4'd8, 3'd0}: font_row = 4'b0110;
			{4'd8, 3'd1}: font_row = 4'b1001;
			{4'd8, 3'd2}: font_row = 4'b0110;
			{4'd8, 3'd3}: font_row = 4'b1001;
			{4'd8, 3'd4}: font_row = 4'b0110;
			// 9
			{4'd9, 3'd0}: font_row = 4'b0110;
			{4'd9, 3'd1}: font_row = 4'b1001;
			{4'd9, 3'd2}: font_row = 4'b0111;
			{4'd9, 3'd3}: font_row = 4'b0001;
			{4'd9, 3'd4}: font_row = 4'b1110;
			default:      font_row = 4'b0000;
		endcase
	endfunction

	wire       in_txt_y = in_pill && (ly >= 4'd5) && (ly <= 4'd9);
	wire [3:0] ty_full  = ly - 4'd5;
	wire [2:0] ty       = ty_full[2:0]; // 0..4

	wire       in_min   = in_txt_y && (lx >= 8'd159) && (lx <= 8'd162);
	wire       in_colon = in_txt_y && (lx == 8'd164) && ((ty == 3'd1) || (ty == 3'd3));
	wire       in_tens  = in_txt_y && (lx >= 8'd166) && (lx <= 8'd169);
	wire       in_ones  = in_txt_y && (lx >= 8'd171) && (lx <= 8'd174);

	wire [7:0] min_off  = lx - 8'd159;
	wire [7:0] tens_off = lx - 8'd166;
	wire [7:0] ones_off = lx - 8'd171;
	wire [1:0] min_col  = 2'd3 - min_off[1:0];
	wire [1:0] tens_col = 2'd3 - tens_off[1:0];
	wire [1:0] ones_col = 2'd3 - ones_off[1:0];

	wire [3:0] min_bits  = font_row(dig_min,  ty);
	wire [3:0] tens_bits = font_row(dig_tens, ty);
	wire [3:0] ones_bits = font_row(dig_ones, ty);

	wire text_px = (in_min  && min_bits[min_col])   ||
	               in_colon                         ||
	               (in_tens && tens_bits[tens_col]) ||
	               (in_ones && ones_bits[ones_col]);

	// -------------------------------------------------------------------------
	// 4. Color Compositing (translucent dark-navy pill + vibrant cyan/white HUD)
	// -------------------------------------------------------------------------
	wire [7:0] bg_r = {2'b00, vid_r[7:2]};
	wire [7:0] bg_g = {2'b00, vid_g[7:2]} + 8'h08;
	wire [7:0] bg_b = {2'b00, vid_b[7:2]} + 8'h12;

	reg [7:0] r_mux, g_mux, b_mux;
	always @* begin
		if (!in_pill) begin
			r_mux = vid_r;
			g_mux = vid_g;
			b_mux = vid_b;
		end else if (is_border) begin
			r_mux = 8'h88; g_mux = 8'hB0; b_mux = 8'hC8; // Soft slate-cyan border
		end else if (bar_head) begin
			r_mux = 8'hFF; g_mux = 8'hFF; b_mux = 8'hFF; // Crisp white playhead
		end else if (bar_hi_row) begin
			r_mux = 8'h68; g_mux = 8'hEC; b_mux = 8'hFF; // Bright cyan top edge
		end else if (bar_filled) begin
			r_mux = 8'h20; g_mux = 8'hD4; b_mux = 8'hFF; // Vibrant NSO cyan fill
		end else if (glyph_px) begin
			r_mux = has_buf ? 8'h58 : 8'h58;
			g_mux = has_buf ? 8'hE8 : 8'h68;
			b_mux = has_buf ? 8'hFF : 8'h78;
		end else if (text_px) begin
			r_mux = has_buf ? 8'hE8 : 8'h88;
			g_mux = has_buf ? 8'hF4 : 8'h98;
			b_mux = has_buf ? 8'hFF : 8'hA8;
		end else if (bar_frame || bar_tick) begin
			r_mux = 8'h48; g_mux = 8'h64; b_mux = 8'h78; // Track outline & 25/50/75% ticks
		end else if (in_bar_inner) begin
			r_mux = 8'h10; g_mux = 8'h1C; b_mux = 8'h28; // Deep unfilled groove
		end else begin
			r_mux = bg_r;  g_mux = bg_g;  b_mux = bg_b;  // Translucent dark-navy pill
		end
	end

	assign out_r = r_mux;
	assign out_g = g_mux;
	assign out_b = b_mux;

endmodule
