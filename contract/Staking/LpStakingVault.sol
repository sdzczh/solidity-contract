pragma solidity 0.8.13;
// SPDX-License-Identifier: MIT
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/math/SafeMath.sol";
 
contract LpStakingVault is ERC20, Ownable{

    //质押时间 15天
    uint256 public PLEDGE_TIMES = 15 * 24 * 60 * 60;
    
    mapping(address => PledgeOrder) public _orders;

    // LP token address
    ERC20 public _lpToken;
    // reward token address
    ERC20 public _tokens;

    //百分之二收益
    uint256 public _Fee = 2;

    //全网lp质押总额
    uint256 public _totalLpPledge = 0;
    //全网计息代币数量总和（收益计算基数，不是实际质押的币）
    uint256 public _totalTokenPledge = 0;

    //是否存在质押 可领取金额
    struct PledgeOrder {
        bool isExist;
        bool isCheck;
        uint256 lpAmount;
        uint256 tokenAmount;
        uint256 receiveAmount;
        uint256 endTime;
    }
 
    constructor(address lpToken_, address rewardToken_) ERC20("Staking Vault", "sVLT") {
        _lpToken = ERC20(lpToken_);
        _tokens = ERC20(rewardToken_);
    }
	
	//质押lp
	//质押之前需要先调用lp合约的approve方法 获取授权
    function pledgeToken(uint256 _amount) public{
        require(address(msg.sender) == address(tx.origin), "no contract");
        require(!_orders[msg.sender].isExist, "Already pledged");
		    _lpToken.transferFrom(msg.sender, address(this), _amount);
        _orders[msg.sender] = PledgeOrder(
        true,
        false,
        _amount,
        0,
        0,
        0
        );
    }

	  //到期提取质押的 LP 本金与收益
    function takeProfit() public {
        require(address(msg.sender) == address(tx.origin), "no contract");
        PledgeOrder storage order = _orders[msg.sender];
        require(order.isExist && order.isCheck, "Not checked");
        require(block.timestamp >= order.endTime, "time no come");
        uint256 profits = order.receiveAmount;

        require(_tokens.balanceOf(address(this)) >= profits, "no balance");

        uint256 lpAmount = order.lpAmount;
        uint256 tokenAmount = order.tokenAmount;
        _totalLpPledge -= lpAmount;
        _totalTokenPledge -= tokenAmount;

        order.isExist = false;
        order.isCheck = false;
        order.lpAmount = 0;
        order.tokenAmount = 0;
        order.receiveAmount = 0;
        order.endTime = 0;

        _lpToken.transfer(address(msg.sender), lpAmount);
        _tokens.transfer(address(msg.sender), profits);
    }

    //管理员校验
    //用户地址 计息代币数量（收益计算基数） 是否通过校验
    function check(address _target, uint256 _tokenAmount, bool _isCheck) public onlyOwner{
        PledgeOrder storage order = _orders[_target];
        require(order.isExist, "No pledge");
        require(!order.isCheck, "Already checked");
        order.isCheck = _isCheck;
        if(_isCheck){
            order.tokenAmount = _tokenAmount;
            order.receiveAmount = _tokenAmount * (100 + _Fee) / 100;
            order.endTime = block.timestamp + PLEDGE_TIMES;
            _totalLpPledge += order.lpAmount;
            _totalTokenPledge += _tokenAmount;
        }else{
            _lpToken.transfer(_target, order.lpAmount);
            order.isExist = false;
            order.lpAmount = 0;
        }
        
    }

	  //查询收益
    function queryProfit(address _target) public view returns(uint256) {
        require(address(msg.sender) == address(tx.origin), "no contract");
        PledgeOrder memory order = _orders[_target];
        return order.receiveAmount;
    }

	  //查询指定地址lp质押数量
    function queryLpAmount(address _target) public view returns(uint256) {
        require(address(msg.sender) == address(tx.origin), "no contract");
        PledgeOrder memory order = _orders[_target];
        return order.lpAmount;
    }

	  //查询指定地址质押剩余时间(单位 秒）
    function queryEndSTimes(address _target) public view returns(uint256) {
        require(address(msg.sender) == address(tx.origin), "no contract");
        PledgeOrder memory order = _orders[_target];
        return order.endTime > block.timestamp ? order.endTime - block.timestamp : 0;
    }

	  //查看总LP质押数量
    function queryTotalLpAmount() public view returns(uint256) {
        return _totalLpPledge;
    }

	  //查看全网计息代币数量总和（收益计算基数）
    function getParentProfitToken() public view returns(uint256) {
        return _totalTokenPledge;
    }

    //修改质押时间(单位 秒）
    function setTimes(uint256 _times) public onlyOwner {
		    PLEDGE_TIMES = _times;
    }

    //提取主链币余额
    function claimBalance(address _target) public onlyOwner{
        payable(_target).transfer(address(this).balance);
    }

    //提取代币
    function claimToken(address _target, address token, uint256 amount) public onlyOwner{
        IERC20(token).transfer(_target, amount);
    }
}