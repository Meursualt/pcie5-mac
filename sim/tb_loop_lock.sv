// At Gen2, four continuous EIOS are required. A lost symbol lock must
// break the run, while ordinary PIPE rate compensation must preserve it.
module tb_loop_lock #(parameter int W=32);
    import pcie_pkg::*;
    bit clk, rst_n, rx_valid, rx_data_valid;
    bit [W-1:0] rx_data;
    wire loop_end;
    always #1 clk=!clk;
    pcie_phy_rx #(.LANES(1),.PIPE_WIDTH(W)) dut(
        .clk,.rst_n,.state(pcie_pkg::LB_ACTIVE),.gen(3'd2),
        .disable_scramble(1'b0),.precode(1'b0),.check_pattern(1'b0),.seed_index(3'b0),
        .rx_valid,.rx_data_valid,.rx_start_block(1'b0),.rx_elec_idle(1'b0),.rx_header(2'b0),
        .rx_status(3'b0),.rx_data,.rx_k({W/8{1'b1}}),.active(1'b1),
        .link_width(5'd1),.lane_base(4'd0),.reversed(1'b0),.clear_runs(1'b0),
        .capture_data(1'b0),.framing_error(1'b0),.loop_end);
    task automatic eios(input bit final_set);
        for (int offset=0;offset<32;offset+=W) begin
            rx_data=W'(32'h7c7c7cbc>>offset);
            rx_data_valid=1;
            @(posedge clk);
            if (loop_end!==(final_set && offset+W==32))
                $fatal(1,"W=%0d final=%b bit=%0d loop_end=%b",W,final_set,offset,loop_end);
            @(negedge clk); rx_data_valid=0;
            @(posedge clk);
            if (loop_end) $fatal(1,"exit during RxDataValid gap");
            @(negedge clk);
        end
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1; rx_valid=1;
        repeat(3) eios(0);
        rx_valid=0; rx_data_valid=1;
        @(negedge clk); rx_data_valid=0;
        @(negedge clk); rx_valid=1;
        repeat(3) eios(0);
        eios(1);
        $display("PASS Gen2 W=%0d three EIOS, lost lock, four new EIOS across PIPE gaps",W);
        $finish;
    end
endmodule
