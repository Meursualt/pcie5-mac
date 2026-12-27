// Base 5.0 sections 4.2.6.2.1 and 4.2.6.2.3. Track a symbolic
// Polling sequence with fixed Symbol 6 and any training controls.
module proof_polling (
    input logic clk, rst_n, clear, os_valid, inverted, pad_link, pad_lane,
    input logic [3:0] os_kind, keep,
    input logic [79:0] ts,
    input logic [1:0] mode,
    input logic [7:0] symbol6
);
    import pcie_pkg::*;
    logic started=0;
    logic [1:0] check_kind;
    logic [7:0] target;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) begin check_kind<=mode; target<=symbol6; end
    end
    // Pad flags and symbol bytes normally come from the same K codes.
    wire [79:0] decoded={ts[79:24],pad_lane ? PAD : ts[23:16],pad_link ? PAD : ts[15:8],ts[7:0]};
    wire [3:0] run;
    wire [79:0] last;
    wire ts2, link_pad, lane_pad;
    pcie_ts_watch dut(.*,.ts(decoded),.state(check_kind==3 ? POLL_CONFIG : POLL_ACTIVE),
        .legacy(1'b1),.check_retimers(1'b0),.data_k(4'd0),.data(32'd0),.idles(),.disable_pair());

    // Modes 0 and 1 distinguish normal TS1 from the compliance request.
    // TS2 is eligible in both Polling states (modes 2 and 3).
    wire first=check_kind==0 ? (!ts[44] || ts[42]) : ts[44] && !ts[42];
    wire hit=check_kind[1] ? os_kind==OS_TS2 : os_kind==OS_TS1 && first;
    wire qualified=pad_link && pad_lane && ts[55:48]==target && hit;
    logic [7:0] history;
    always_ff @(posedge clk) begin
        if (!rst_n || clear) history<=0;
        else if (os_valid && (os_kind==OS_TS1 || os_kind==OS_TS2) && !inverted)
            history<=qualified ? {history[6:0],1'b1} : 0;
        else if (|keep || (os_valid && os_kind!=OS_SKP && os_kind!=OS_CTL && os_kind!=OS_EIEOS))
            history<=0;
    end
    wire kind_ok=check_kind[1] ? ts2 : !ts2 && (last[44] && !last[42])==check_kind[0];
    wire match=kind_ok && link_pad && lane_pad && last[55:48]==target;
    always_comb begin
        if (!started) assume(!rst_n);
        if (started && rst_n) begin
            assert(run<=8);
            if (run!=0 && link_pad && lane_pad) assert(last[23:8]=={PAD,PAD});
            for (int i=0;i<8;i++) assert(history[i]==(match && run>i));
            for (int i=0;i<4;i++) cover(check_kind==i && &history);
        end
    end
endmodule
