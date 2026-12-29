// Base 5.0 section 2.2.8. PCIe message codes are decoded together with
// their routing bits and Fmt. A message is retired once per DL handshake.
module pcie_messages #(parameter bit ROOT_PORT=0) (
    input  logic clk, rst_n, dl_up,
    input  logic [15:0] bdf,
    input  logic message_valid, old_post,
    input  logic [159:0] message,
    input  logic [2:0] report,
    input  logic turn_off, quiescent, aspm_reject,
    output logic turn_off_seen, turn_off_ack,
    output logic [3:0] intx,
    output logic [9:0] slot_power,
    output logic [2:0] remote_errors,
    output logic pme,
    output logic [15:0] pme_id,
    output logic unsupported_msg, malformed_msg, silent_msg,
    output logic valid,
    input  logic ready,
    output logic [127:0] packet
);
    import pcie_tlp_pkg::*;
    wire [7:0] code=message[63:56];
    wire [7:0] kind=message[7:0];
    wire local_msg=kind==8'h34;
    wire ignored=local_msg && (code==8'h40 || code==8'h41 || code==8'h43 ||
                              code==8'h44 || code==8'h45 || code==8'h47 || code==8'h48);
    wire power_limit=!ROOT_PORT && kind==8'h74 && code==8'h50;
    wire unlock=!ROOT_PORT && kind==8'h33 && code==0;
    wire active_nak=!ROOT_PORT && local_msg && code==8'h14;
    wire interrupt_code=code[7:3]==5'b00100;
    wire int_event=ROOT_PORT && local_msg && interrupt_code;
    wire off_msg=!ROOT_PORT && kind==8'h33 && code==8'h19;
    wire ack_msg=ROOT_PORT && kind==8'h35 && code==8'h1b;
    wire pme_msg=ROOT_PORT && kind==8'h30 && code==8'h18;
    wire error_code_match=code==8'h30 || code==8'h31 || code==8'h33;
    wire err_msg=ROOT_PORT && kind==8'h30 && error_code_match;
    // Check the required TC before routing or support decisions.
    wire tc0_only=interrupt_code || error_code_match || code==0 || code==8'h50 ||
                  code==8'h14 || code==8'h18 || code==8'h19 || code==8'h1b;
    // Tables 2-25 and F-1. Other routes are undefined combinations (2.3.1).
    wire [2:0] route=kind[2:0];
    wire vdm1=code==8'h7f && (route==0 || route==2 || route==3 || route==4);
    assign silent_msg=message_valid && (ignored || vdm1);
    wire known=power_limit || unlock || active_nak || int_event || off_msg || ack_msg || pme_msg || err_msg;
    wire decoded=message_valid && !malformed_msg;
    wire good=decoded && !(message[6] && message[22]);
    assign malformed_msg=message_valid && ((tc0_only && message[14:12]!=0) ||
                         (power_limit && length_dw(message[31:0])!=1));
    assign unsupported_msg=decoded && !known && !silent_msg;
    assign pme=good && pme_msg;
    assign pme_id=swap16(message[47:32]);
    assign remote_errors=good && err_msg ? {code==8'h33,code==8'h31,code==8'h30} : 0;

    logic [2:0] pending;
    logic power_queued, turn_q;
    // Base 5.0 6.2.3.2. Serve every pending severity before repeating
    // the highest one. Only the lower two can remain after the first grant.
    logic [1:0] remaining;
    wire [2:0] batch=|remaining ? {1'b0,remaining} : pending;
    wire [2:0] selected=batch[2] ? 4 : batch[1] ? 2 : 1;
    wire [7:0] error_code=batch[2] ? 8'h33 : batch[1] ? 8'h31 : 8'h30;
    // Each role has one power message. Select its payload while waiting
    // for outstanding requests to drain (5.3.3.2.1).
    wire queue_power=ROOT_PORT ? turn_off && !turn_q : good && off_msg;
    wire priority_msg=ROOT_PORT ? aspm_reject : |pending;
    assign valid=(dl_up && priority_msg) || &{dl_up,power_queued,quiescent};
    if (ROOT_PORT) assign packet=aspm_reject ? message_header(bdf,4,8'h14) :
                                             message_header(bdf,3,8'h19);
    else assign packet=|pending ? message_header(bdf,0,error_code) : message_header(bdf,5,8'h1b);

    always_ff @(posedge clk) begin
        if (!rst_n || !dl_up) begin
            intx<=0; slot_power<=0; pending<=0; remaining<=0; power_queued<=0;
            turn_off_seen<=0; turn_q<=rst_n && turn_off;
            turn_off_ack<=rst_n && ROOT_PORT && (turn_off || turn_off_seen || turn_off_ack);
        end else begin
            turn_q<=turn_off;
            if (good && int_event && !old_post) intx[code[1:0]]<=!code[2];
            if (good && power_limit) slot_power<=message[137:128];
            if (queue_power) begin
                power_queued<=1; turn_off_seen<=1;
                if (ROOT_PORT) turn_off_ack<=0;
            end
            if (good && ack_msg && !old_post) turn_off_ack<=1;
            if (valid && ready && !priority_msg) begin
                power_queued<=0;
                if (!ROOT_PORT) turn_off_ack<=1;
            end
            if (!ROOT_PORT) begin
                if (ready && valid) remaining<=batch[1:0] & ~selected[1:0];
                pending<=(pending & ~(ready && valid ? selected : 3'b0)) | report;
            end
        end
    end
endmodule
