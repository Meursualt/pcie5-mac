// An elastic-buffer fault takes priority even on a bad Sync Header.
module tb_sync_buffer;
    import pcie_pkg::*;
    bit clk, rst_n, step, first;
    bit [15:0] headers;
    bit [23:0] status;
    bit [255:0] raw;
    wire [7:0] lane_error, align_control;
    wire rx_error, valid, marker;
    always #5 clk=!clk;

    pcie_phy_rx #(.LANES(8)) rx(.clk,.rst_n,.state(pcie_pkg::L0),.gen(3'd5),
        .disable_scramble(1'b0),.precode(1'b0),.check_pattern(1'b0),.seed_index(24'd0),
        .rx_valid(8'hff),.rx_data_valid({8{step}}),.rx_start_block({8{first}}),.rx_elec_idle(8'd0),
        .rx_header(headers),.rx_status(status),.rx_data(raw),.rx_k(32'd0),.active(8'hff),
        .link_width(5'd8),.lane_base(4'd0),.reversed(1'b0),.clear_runs(1'b0),.capture_data(rst_n),
        .framing_error(1'b0),.lane_error,.block_align_control(align_control),
        .stream_valid(valid),.os_boundary(marker),.rx_error);

    task automatic inject(input int lane, input bit [1:0] sync, input bit [2:0] fault);
        rst_n=0; repeat(2) @(negedge clk);
        rst_n=1; step=1; headers={8{HDR_OS}};
        for (int j=0;j<4;j++) begin
            first=j==0;
            raw={8{j==0 ? 32'h878787e1 : 32'h87878787}};
            @(negedge clk);
        end
        if (align_control!==0 || rx_error) $fatal(1,"SDS did not open stream");
        first=1; headers={8{HDR_DATA}}; headers[2*lane+:2]=sync;
        status[3*lane+:3]=fault;
        @(posedge clk);
        if (rx_error!==1 || lane_error!==(8'b1<<lane) || valid || marker)
            $fatal(1,"late buffer fault lane=%0d sync=%b status=%b",lane,sync,fault);
        @(negedge clk);
        first=0; step=0; status=0;
        repeat(3) begin
            @(posedge clk);
            if (rx_error || valid || marker || align_control!==8'hff)
                $fatal(1,"repeated fault or leaked data");
        end
    endtask

    initial begin
        for (int lane=0;lane<=7;lane+=7)
            for (int sync=0;sync<4;sync+=3) begin
                inject(lane,sync,3'b101);
                inject(lane,sync,3'b110);
            end
        $display("PASS 8 Gen5 x8 Sync Header and elastic-buffer faults reported immediately");
        $finish;
    end
endmodule
