// Base 5.0 sections 4.2.4.1 and 4.2.6.3.5. Choose a TS2 signature
// arbitrarily and shift in one bit per matching set, independently of
// the watcher's saturating count. Do not require the peer to train.
module proof_training (
    input logic clk, rst_n, clear, os_valid, inverted, pad_link, pad_lane,
    input logic [3:0] os_kind, keep,
    input logic [79:0] ts,
    input logic [1:0] mode,
    input logic [56:0] signature
);
    import pcie_pkg::*;
    logic started=0, legacy, check_retimers;
    logic [56:0] target;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) begin
            target<=signature;
            legacy<=!mode[1];
            check_retimers<=mode==1;
        end
    end
    wire [3:0] run;
    wire [79:0] last;
    wire ts2, link_pad, lane_pad, disable_pair;
    pcie_ts_watch dut(.*,.state(CFG_COMPLETE),.data_k(4'd0),.data(32'd0),.idles());

    // Only a non-PAD Link/Lane number can qualify. At Gen1 a port
    // advertising Retimer detection must also match both presence bits.
    wire address=!pad_link && !pad_lane && {ts[55:48],ts[23:8]}==target[23:0];
    wire hit=address && ts[39:33]==target[30:24] &&
             (!check_retimers || ts[45:44]==target[32:31]) &&
             (legacy || ts[79:56]==target[56:33]);
    logic [7:0] sets;
    logic [1:0] requests;
    always_ff @(posedge clk) begin
        if (!rst_n || clear) begin
            sets<=0;
            requests<=0;
        end else if (os_valid && os_kind==OS_TS2 && !inverted) begin
            sets<=hit ? {sets[6:0],1'b1} : 0;
            requests<={requests[0],address && ts[43]};
        end else if (|keep || (os_valid && os_kind!=OS_SKP && os_kind!=OS_CTL && os_kind!=OS_EIEOS)) begin
            sets<=0;
            requests<=0;
        end
    end
    wire numbered=run!=0 && ts2 && !link_pad && !lane_pad &&
                  {last[55:48],last[23:8]}==target[23:0];
    wire match=numbered && last[39:33]==target[30:24] &&
               (!check_retimers || last[45:44]==target[32:31]) &&
               (legacy || last[79:56]==target[56:33]);
    always_comb begin
        if (!started) assume(!rst_n);
        if (started && rst_n) begin
            assert(run<=8);
            for (int i=0;i<8;i++) assert(sets[i]==(match && run>i));
            if (legacy) begin
                assert(requests[0]==(numbered && last[43]));
                assert((&requests)==(numbered && disable_pair));
                cover(check_retimers && (&requests) && sets==1);
                cover((&sets) && requests==1);
            end
            cover(!legacy && (&sets));
        end
    end
endmodule
